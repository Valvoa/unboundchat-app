// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../../../core/database/database_encryption.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/storage/private_file_store.dart';

/// Reads the existing owner key; never creates or replaces a database root.
typedef PrivateFileRootKeyReader =
    Future<String?> Function(LocalDataIdentity owner);

/// Domain-separated derivation using the same vetted HKDF/SHA-256 primitive as
/// Hermes. Its domain is distinct, so Hermes bytes and keys stay unchanged.
final class PrivateFileKeys {
  PrivateFileKeys({PrivateFileRootKeyReader? readRoot})
    : _readRoot = readRoot ?? DatabaseEncryptionManager.instance.readKey;
  final PrivateFileRootKeyReader _readRoot;

  static Uint8List context(PrivateFileBinding binding, {int keyId = 1}) {
    final output = BytesBuilder(copy: false);
    for (final value in [
      'unboundchat-private-file-key:v1',
      binding.ownerNamespace,
      binding.objectId,
      binding.revision.toString(),
      keyId.toString(), // Root key id is part of per-object derivation.
    ]) {
      final bytes = utf8.encode(value);
      final size = Uint8List(4);
      ByteData.sublistView(size).setUint32(0, bytes.length);
      output
        ..add(size)
        ..add(bytes);
    }
    return output.takeBytes();
  }

  static final _rootKeyPattern = RegExp(r'^[0-9a-f]{64}$');

  /// Derives the per-object key and hands the callback a [SecretKey], so no
  /// caller in this codec ever holds raw key bytes.
  ///
  /// What this actually guarantees: the decoded root and the key buffer this
  /// codec owns are overwritten with zeroes before [withKey] returns, on both
  /// the success and the failure path, and the destroyed key can no longer be
  /// used. What it cannot guarantee: the root arrives as an immutable Dart
  /// [String] from the database key store, so that copy lives until it is
  /// collected; `package:cryptography` returns an HKDF buffer that does not
  /// overwrite itself on destroy; and a key handed to `Isolate.run` is copied
  /// into the worker isolate, out of this isolate's reach (that copy dies with
  /// the short-lived worker). Callers must not retain the key or start work
  /// that outlives the callback.
  Future<T> withKey<T>(
    PrivateFileBinding binding,
    Uint8List salt,
    Future<T> Function(SecretKey key) action, {
    int keyId = 1,
  }) async {
    if (keyId != 1) {
      throw const PrivateFileException(AppErrorCode.privateFileKeyUnavailable);
    }
    if (salt.length != 16) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    final text = await _readRoot(binding.owner);
    if (text == null || !_rootKeyPattern.hasMatch(text)) {
      throw const PrivateFileException(AppErrorCode.privateFileKeyUnavailable);
    }
    final bytes = Uint8List.fromList([
      for (var i = 0; i < text.length; i += 2)
        int.parse(text.substring(i, i + 2), radix: 16),
    ]);
    final root = SecretKeyData(bytes, overwriteWhenDestroyed: true);
    SecretKeyData? derived;
    SecretKeyData? key;
    try {
      derived = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: root,
        nonce: salt,
        info: context(binding, keyId: keyId),
      );
      // The HKDF result is not self-overwriting, and its buffer is not
      // reachable as a plain list; the copy owned here is the one that can be
      // and is erased.
      key = SecretKeyData(
        Uint8List.fromList(derived.bytes),
        overwriteWhenDestroyed: true,
      );
      return await action(key);
    } finally {
      key?.destroy();
      derived?.destroy();
      root.destroy();
      bytes.fillRange(0, bytes.length, 0);
    }
  }
}
