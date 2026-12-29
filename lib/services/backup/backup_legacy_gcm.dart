part of 'backup_encryption_service.dart';

// GCM's GHASH field multiplication follows the installed cryptography 2.9.0
// DartAesGcm implementation (Apache-2.0, Copyright 2019-2020 Gohilla).
// Its one-shot MAC is private and its stream API collects the entire message.
// This read-only adapter keeps the same field arithmetic across 16-byte blocks;
// AES and counter mode remain the library's public, streaming implementation.
final class _LegacyGhash {
  _LegacyGhash(Uint8List key) : _h = ByteData.sublistView(key);
  final ByteData _h;
  final Uint8List _block = Uint8List(16);
  final List<int> _state = [0, 0, 0, 0];
  int _used = 0;
  int _length = 0;

  void add(List<int> chunk) {
    _length += chunk.length;
    for (final byte in chunk) {
      _block[_used++] = byte;
      if (_used == 16) {
        _multiply();
        _used = 0;
      }
    }
  }

  void _multiply() {
    final data = ByteData.sublistView(_block);
    var x0 = _state[0] ^ data.getUint32(0);
    var x1 = _state[1] ^ data.getUint32(4);
    var x2 = _state[2] ^ data.getUint32(8);
    var x3 = _state[3] ^ data.getUint32(12);
    var z0 = 0;
    var z1 = 0;
    var z2 = 0;
    var z3 = 0;
    for (var bit = 0; bit < 128; bit++) {
      if ((_h.getUint32((bit ~/ 32) * 4) & (1 << (31 - bit % 32))) != 0) {
        z0 ^= x0;
        z1 ^= x1;
        z2 ^= x2;
        z3 ^= x3;
      }
      final carry = x3 & 1;
      x3 = (x3 >> 1) | ((x2 & 1) << 31);
      x2 = (x2 >> 1) | ((x1 & 1) << 31);
      x1 = (x1 >> 1) | ((x0 & 1) << 31);
      x0 >>= 1;
      if (carry != 0) x0 ^= 0xe1000000;
    }
    _state.setAll(0, [z0, z1, z2, z3]);
  }

  Mac finish(List<int> mask) {
    if (_used != 0) {
      _block.fillRange(_used, 16, 0);
      _multiply();
    }
    _block.fillRange(0, 16, 0);
    ByteData.sublistView(_block).setUint64(8, _length * 8);
    _multiply();
    final tag = Uint8List(16);
    final data = ByteData.sublistView(tag);
    for (var i = 0; i < 4; i++) {
      data.setUint32(i * 4, _state[i]);
    }
    for (var i = 0; i < 16; i++) {
      tag[i] ^= mask[i];
    }
    return Mac(tag);
  }
}

extension _BackupLegacyGcm on BackupEncryptionService {
  Future<void> _decryptLegacyGcm(
    File file,
    File archive,
    SecretKey key,
    Uint8List nonce,
    Mac expected,
    int start,
    int end,
    void Function()? check,
  ) async {
    const ctr = DartAesCtr.with256bits(macAlgorithm: MacAlgorithm.empty);
    final zero = Uint8List(16);
    final h = await ctr.encrypt(zero, secretKey: key, nonce: zero);
    final j0 = Uint8List(16)..setRange(0, 12, nonce);
    j0[15] = 1;
    final mask = await ctr.encrypt(zero, secretKey: key, nonce: j0);
    final hash = _LegacyGhash(Uint8List.fromList(h.cipherText));
    var received = 0;
    Stream<List<int>> authenticatedInput() async* {
      await for (final chunk in BackupBuffers.track(
        file.openRead(start, end),
      )) {
        check?.call();
        received += chunk.length;
        hash.add(chunk);
        yield chunk;
      }
      if (received != end - start || hash.finish(mask.cipherText) != expected) {
        throw const BackupException(
          'Invalid security key or corrupted data',
          BackupErrorType.invalidSecurityKey,
        );
      }
    }

    // GCM starts its CTR payload at inc32(J0), with no additional data in every
    // supported legacy backup envelope. The authenticated stream must finish
    // before the temporary plaintext can be consumed, avoiding a second-read
    // race if the user's archive changes while authentication is in progress.
    j0[15] = 2;
    await BackupBlob.writeStream(
      ctr.decryptStream(
        authenticatedInput(),
        secretKey: key,
        nonce: j0,
        mac: Mac.empty,
      ),
      archive,
      expectedBytes: end - start,
      check: check,
    );
  }
}
