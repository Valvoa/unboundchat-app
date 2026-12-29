// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/departed_account_erasure.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/storage/shared_secure_storage.dart';
import 'device_public_keys.dart';
import '../storage/secure_storage_read_cache.dart';
import 'protocol/secure_protocol_store.dart';
import '../hermes/hermes_e2e_gateway_store.dart';

export 'device_public_keys.dart';

/// Device-local E2E authority. Private seeds never cross this public interface.
///
/// One atomic secure record prevents half-created identities. All foreground
/// handles serialize within their isolate. Background engines MUST use
/// [DeviceKeyStore.reader]; the plugin has no cross-engine compare-and-swap.
/// Every key read consults the backend so OS invalidation cannot be hidden by a
/// memory snapshot. Decoded grace expiry is checked on every operation.
final class DeviceKeyStore {
  DeviceKeyStore({
    required this.identity,
    FlutterSecureStorage storage = platformStorage,
    DateTime Function()? now,
    void Function()? requireCurrent,
  }) : _storage = storage,
       _now = now ?? DateTime.now,
       _readOnly = false,
       _requireCurrent = requireCurrent;

  /// Opens existing authority only. Background jobs cannot create or rotate it.
  DeviceKeyStore.reader({
    required this.identity,
    FlutterSecureStorage storage = platformStorage,
    DateTime Function()? now,
  }) : _storage = storage,
       _now = now ?? DateTime.now,
       _readOnly = true,
       _requireCurrent = null;

  /// Android uses Keystore RSA-OAEP wrapping and AES-GCM, with no prompt.
  /// Disabling automatic reset prevents an unreadable identity becoming a new
  /// identity silently. Apple records never sync or migrate to another device.
  static const platformStorage = SharedSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
    mOptions: MacOsOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
    wOptions: WindowsOptions(useBackwardCompatibility: true),
  );

  /// A single prior encryption key may live for at most seven days.
  static const maxGracePeriod = Duration(days: 7);
  static const _logicalKey = 'e2e_device_keys_v1';
  static final _queues = <String, Future<void>>{};
  static final _readFaults = Expando<Set<String>>();
  final LocalDataIdentity identity;
  final FlutterSecureStorage _storage;
  final DateTime Function() _now;
  final bool _readOnly;
  final void Function()? _requireCurrent;

  String get _key => identity.isGuest
      ? _logicalKey
      : 'unboundchat.${identity.namespace}.$_logicalKey';

  bool get _hasReadFault => _readFaults[_storage]?.contains(_key) ?? false;

  Future<T> _serial<T>(
    Future<T> Function() operation, {
    void Function()? onSuccess,
  }) async {
    final previous = _queues[_key];
    final release = Completer<void>();
    _queues[_key] = release.future;
    try {
      if (previous != null) await previous;
      _requireCurrent?.call();
      final result = await operation();
      _requireCurrent?.call();
      onSuccess?.call();
      return result;
    } on DeviceKeyStoreException {
      rethrow;
    } on Object {
      // Dependencies can echo the input value; discard their text and cause.
      throw DeviceKeyStoreException();
    } finally {
      release.complete();
      if (identical(_queues[_key], release.future)) {
        unawaited(_queues.remove(_key));
      }
    }
  }

  void _requireWriter() {
    if (_readOnly) throw StateError('Background key store is read-only');
  }

  /// Creates device keys once; owner authority is created only when requested.
  Future<DevicePublicKeys> loadOrCreate({bool createOwnerKey = false}) =>
      _serial(() async {
        _requireWriter();
        var record = await _read();
        if (record != null && _hasReadFault) {
          if (createOwnerKey && record.owner == null) {
            throw DeviceKeyStoreException();
          }
          return record.publicKeys();
        }
        record ??= _KeyRecord(
          signing: await Ed25519().newKeyPair(),
          encryption: await X25519().newKeyPair(),
        );
        if (createOwnerKey && record.owner == null) {
          record.owner = await Ed25519().newKeyPair();
        }
        await _write(record);
        return record.publicKeys();
      });

  /// Reads public identity without creating any authority.
  Future<DevicePublicKeys> publicKeys() =>
      _serial(() async => (await _required()).publicKeys());

  /// Signs bytes with the device key, or explicitly with owner authority.
  Future<Signature> sign(List<int> message, {bool owner = false}) =>
      _serial(() async {
        final record = await _required();
        final pair = owner ? record.owner : record.signing;
        if (pair == null) throw StateError('Owner key is not present');
        return Ed25519().sign(message, keyPair: pair);
      });

  /// Verifies a signature against its supplied public Ed25519 key.
  Future<bool> verify(List<int> message, Signature signature) =>
      Ed25519().verify(message, signature: signature);

  /// Returns raw X25519 shared secret; callers must apply protocol HKDF with
  /// transcript/context binding before using it as an AES-GCM key.
  Future<SecretKey> agree(
    SimplePublicKey remote, {
    SimplePublicKey? localEncryptionKey,
  }) => _serial(() async {
    if (remote.type != KeyPairType.x25519 || remote.bytes.length != 32) {
      throw ArgumentError('Invalid peer encryption key');
    }
    final record = await _required();
    var pair = record.encryption;
    if (localEncryptionKey != null &&
        localEncryptionKey != await pair.extractPublicKey()) {
      if (record.previous == null ||
          !record.expires!.isAfter(_now().toUtc()) ||
          localEncryptionKey != await record.previous!.extractPublicKey()) {
        throw StateError('Encryption key is no longer available');
      }
      pair = record.previous!;
    }
    final secret = await X25519().sharedSecretKey(
      keyPair: pair,
      remotePublicKey: remote,
    );
    // Reject low-order points even when a crypto backend returns all zeros.
    if ((await secret.extractBytes()).every((byte) => byte == 0)) {
      throw StateError('Invalid shared secret');
    }
    return secret;
  });

  /// Rotates encryption only. Active grace cannot be shortened by rotating
  /// again; callers must wait or explicitly wipe the device identity.
  Future<DevicePublicKeys> rotateEncryptionKey({
    Duration gracePeriod = const Duration(days: 1),
  }) => _serial(() async {
    _requireWriter();
    if (gracePeriod <= Duration.zero || gracePeriod > maxGracePeriod) {
      throw ArgumentError('Grace period must be positive and at most 7 days');
    }
    if (_hasReadFault) throw DeviceKeyStoreException();
    final record = await _required();
    if (record.previous != null) {
      throw StateError('Previous encryption key is still in its grace period');
    }
    record.previous = record.encryption;
    record.expires = _now().toUtc().add(gracePeriod);
    record.encryption = await X25519().newKeyPair();
    await _write(record);
    return record.publicKeys();
  });

  /// Physically prunes expired seeds. Readers reject expiry without writing;
  /// foreground reads and startup also perform this cleanup automatically.
  Future<void> purgeExpiredEncryptionKey() => _serial(() async {
    _requireWriter();
    await _read();
  });

  /// Removes the complete identity, including owner and previous keys, and
  /// confirms absence. Only a [DepartedAccountErasure] for exactly this
  /// identity may do it; partition transitions never erase.
  Future<void> wipe(DepartedAccountErasure erasure) {
    if (erasure.identity != identity) {
      return Future.error(StateError('Erasure names another account'));
    }
    return _serial(() async {
      _requireWriter();
      await HermesE2eGatewayStore.quiesceIdentity(identity);
      await SecureProtocolStore.wipeIdentity(identity, _storage);
      await SecureStorageReadCache.forStore(_storage).mutate(_key, () async {
        await _storage.delete(key: _key);
        if (await _readEncoded() != null) {
          throw StateError('Device key deletion was not durable');
        }
      });
    }, onSuccess: () => _readFaults[_storage]?.remove(_key));
  }

  /// The platform sink for an explicit departure: the departed account's
  /// device keys and E2E records, by namespace. Other accounts stay intact.
  static Future<void> eraseDepartedAccount(DepartedAccountErasure erasure) =>
      DeviceKeyStore(identity: erasure.identity).wipe(erasure);

  Future<_KeyRecord> _required() async =>
      await _read() ?? (throw StateError('Device keys are not initialized'));

  Future<String?> _readEncoded() async {
    try {
      return await _storage.read(key: _key);
    } on TimeoutException {
      // Latch before releasing the slot's queue.
      // SharedSecureStorage owns backend diagnostics.
      (_readFaults[_storage] ??= <String>{}).add(_key);
      throw DeviceKeyStoreException(DeviceKeyReadFailure.readTimedOut);
    } on Exception {
      (_readFaults[_storage] ??= <String>{}).add(_key);
      throw DeviceKeyStoreException(DeviceKeyReadFailure.readFailed);
    }
  }

  Future<_KeyRecord?> _read() async {
    final encoded = await _readEncoded();
    if (encoded == null) {
      if (_hasReadFault) {
        throw DeviceKeyStoreException(DeviceKeyReadFailure.readFailed);
      }
      return null;
    }
    final record = await _KeyRecord.decode(encoded);
    if (record.previous != null && !record.expires!.isAfter(_now().toUtc())) {
      record.previous = null;
      record.expires = null;
      if (!_readOnly && !_hasReadFault) await _write(record);
    }
    return record;
  }

  Future<void> _write(_KeyRecord record) async {
    final encoded = await record.encode();
    _requireCurrent?.call();
    final cache = SecureStorageReadCache.forStore(_storage);
    await cache.mutate(_key, () => _storage.write(key: _key, value: encoded));
    if (await _readEncoded() != encoded) {
      throw StateError('Device key write was not durable');
    }
  }
}

final class _KeyRecord {
  _KeyRecord({required this.signing, required this.encryption, this.owner});
  final SimpleKeyPair signing;
  SimpleKeyPair encryption;
  SimpleKeyPair? owner;
  SimpleKeyPair? previous;
  DateTime? expires;

  Future<DevicePublicKeys> publicKeys() async => DevicePublicKeys(
    signingKey: await signing.extractPublicKey(),
    encryptionKey: await encryption.extractPublicKey(),
    ownerKey: await owner?.extractPublicKey(),
  );

  Future<String> encode() async => jsonEncode({
    'v': 1,
    'signing': base64Encode(await signing.extractPrivateKeyBytes()),
    'encryption': base64Encode(await encryption.extractPrivateKeyBytes()),
    if (owner case final pair?)
      'owner': base64Encode(await pair.extractPrivateKeyBytes()),
    if (previous case final pair?) ...{
      'previous': base64Encode(await pair.extractPrivateKeyBytes()),
      'expires': expires!.toIso8601String(),
    },
  });

  static Future<_KeyRecord> decode(String encoded) async {
    // Never attach the record or a decoder error (which may quote it) to a log.
    final Object? decoded;
    try {
      decoded = jsonDecode(encoded);
    } on FormatException {
      throw DeviceKeyStoreException(DeviceKeyReadFailure.recordInvalid);
    }
    if (decoded is! Map<String, dynamic> || decoded['v'] is! num) {
      throw DeviceKeyStoreException(DeviceKeyReadFailure.recordInvalid);
    }
    final Map<String, dynamic> fields = decoded;
    if (fields['v'] != 1) {
      throw DeviceKeyStoreException(DeviceKeyReadFailure.versionUnsupported);
    }

    List<int> seed(String name) {
      final value = fields[name];
      if (value is! String) {
        throw DeviceKeyStoreException(DeviceKeyReadFailure.recordInvalid);
      }
      try {
        final bytes = base64Decode(value);
        if (bytes.length != 32) {
          throw DeviceKeyStoreException(DeviceKeyReadFailure.recordInvalid);
        }
        return bytes;
      } on FormatException {
        throw DeviceKeyStoreException(DeviceKeyReadFailure.recordInvalid);
      }
    }

    final signing = seed('signing');
    final encryption = seed('encryption');
    final owner = fields.containsKey('owner') ? seed('owner') : null;
    final previous = fields.containsKey('previous') ? seed('previous') : null;
    final expiry = fields['expires'];
    final expires = expiry is String
        ? DateTime.tryParse(expiry)?.toUtc()
        : null;
    if (fields.containsKey('expires') != (previous != null) ||
        (previous != null && expires == null)) {
      throw DeviceKeyStoreException(DeviceKeyReadFailure.recordInvalid);
    }

    final record = _KeyRecord(
      signing: await Ed25519().newKeyPairFromSeed(signing),
      encryption: await X25519().newKeyPairFromSeed(encryption),
      owner: owner == null ? null : await Ed25519().newKeyPairFromSeed(owner),
    );
    if (previous != null) {
      record.previous = await X25519().newKeyPairFromSeed(previous);
      record.expires = expires;
    }
    return record;
  }
}

enum DeviceKeyReadFailure {
  readFailed(AppErrorCode.secureStorageReadFailed),
  readTimedOut(AppErrorCode.secureStorageReadTimedOut),
  recordInvalid(AppErrorCode.deviceKeyRecordInvalid),
  versionUnsupported(AppErrorCode.deviceKeyVersionUnsupported);

  const DeviceKeyReadFailure(this.code);

  final String code;
}

/// A safe error with no platform payload, private record or nested cause.
final class DeviceKeyStoreException extends StateError with LoggableError {
  DeviceKeyStoreException([this.readFailure])
    : super('Device key operation unavailable');

  final DeviceKeyReadFailure? readFailure;

  @override
  String get errorCode => switch (readFailure) {
    DeviceKeyReadFailure.readFailed => AppErrorCode.secureStorageReadFailed,
    DeviceKeyReadFailure.readTimedOut => AppErrorCode.secureStorageReadTimedOut,
    DeviceKeyReadFailure.recordInvalid => AppErrorCode.deviceKeyRecordInvalid,
    DeviceKeyReadFailure.versionUnsupported =>
      AppErrorCode.deviceKeyVersionUnsupported,
    null => AppErrorCode.secureStorageFailureUnclassified,
  };
}
