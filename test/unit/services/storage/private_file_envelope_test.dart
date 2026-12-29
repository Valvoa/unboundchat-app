// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';

const _root =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const _otherRoot =
    'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';

/// Every codec failure must arrive as the taxonomy code, never as a bare
/// FormatException/StateError, so callers can classify without parsing prose.
Matcher _throwsCode(String code) => throwsA(
  isA<PrivateFileException>().having(
    (failure) => failure.errorCode,
    'errorCode',
    code,
  ),
);
String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
PrivateFileBinding _binding(
  int size, {
  LocalDataIdentity? owner,
  String id = 'fixture',
  int revision = 1,
}) => PrivateFileBinding(
  owner: owner ?? const LocalDataIdentity.guest(),
  objectId: id,
  revision: revision,
  logicalLength: size,
);
Stream<List<int>> _stream(List<int> bytes, {int size = 16384}) async* {
  for (var offset = 0; offset < bytes.length; offset += size) {
    yield bytes.sublist(
      offset,
      offset + size > bytes.length ? bytes.length : offset + size,
    );
  }
}

Future<Uint8List> _write(PrivateFileEnvelope codec, List<int> plain) async {
  final output = BytesBuilder();
  final proof = await codec.write(
    binding: _binding(plain.length),
    source: _stream(plain),
    append: (bytes) async => output.add(bytes),
  );
  final bytes = output.takeBytes();
  expect(proof.logicalSha256, sha256.convert(plain).toString());
  expect(proof.ciphertextSha256, sha256.convert(bytes).toString());
  expect(proof.ciphertextLength, bytes.length);
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late PrivateFileEnvelope codec;
  setUp(
    () => codec = PrivateFileEnvelope(
      keys: PrivateFileKeys(readRoot: (_) async => _root),
    ),
  );
  for (final size in [0, 1, 262144, 262145]) {
    test('authenticates complete $size byte object', () async {
      final plain = List<int>.generate(size, (i) => i % 251);
      final bytes = await _write(codec, plain);
      final proof = await codec.verify(
        binding: _binding(size),
        source: _stream(bytes, size: 7),
      );
      expect(proof.logicalSha256, sha256.convert(plain).toString());
      expect(proof.ciphertextSha256, sha256.convert(bytes).toString());
      expect(proof.ciphertextLength, bytes.length);
    });
  }
  test('verifies independent Python cryptography AESGCM/HKDF vector', () async {
    // Synthetic root and bytes [1,2,3]; fixed salt 00..0f, nonce prefix 10..17.
    // Generated independently using cryptography.hazmat HKDF(SHA256) and AESGCM.
    const hex =
        '55435046010100400004000000000000000000030000000100000001000102030405060708090a0b0c0d0e0f101112131415161700000000000000000000000000010010000000000000000300000013ea8c82df101fbf12054fee06da9a9cb9f3105e01010010000000010000002000000030e50acf575450aec827766881e423c9f476bc2914972ce09f2041abd14745e196ef048de720b80622a98327660972f487';
    final bytes = [
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ];
    final proof = await codec.verify(
      binding: _binding(3),
      source: _stream(bytes, size: 1),
    );
    expect(proof.logicalSha256, sha256.convert([1, 2, 3]).toString());
    expect(proof.ciphertextSha256, sha256.convert(bytes).toString());
  });
  test('fresh attempts have fresh salt and nonce prefix', () async {
    final first = await _write(codec, [1, 2, 3]);
    final second = await _write(codec, [1, 2, 3]);
    expect(first.sublist(28, 44), isNot(second.sublist(28, 44)));
    expect(first.sublist(44, 52), isNot(second.sublist(44, 52)));
  });
  test('rejects wrong owner, object, revision and manifest length', () async {
    final bytes = await _write(codec, [1, 2, 3]);
    for (final binding in [
      _binding(3, owner: LocalDataIdentity.authenticated('other')),
      _binding(3, id: 'other'),
      _binding(3, revision: 2),
      _binding(2),
    ]) {
      await expectLater(
        codec.verify(binding: binding, source: _stream(bytes)),
        _throwsCode(AppErrorCode.privateFileAuthenticationFailed),
      );
    }
  });
  test('rejects a different owner root key for the same binding', () async {
    final bytes = await _write(codec, [1, 2, 3]);
    final other = PrivateFileEnvelope(
      keys: PrivateFileKeys(readRoot: (_) async => _otherRoot),
    );
    await expectLater(
      other.verify(binding: _binding(3), source: _stream(bytes)),
      _throwsCode(AppErrorCode.privateFileAuthenticationFailed),
    );
    await expectLater(
      codec.verify(binding: _binding(3), source: _stream(bytes)),
      completes,
    );
  });
  test('rejects tampering in every header and record field', () async {
    final bytes = await _write(codec, [1, 2, 3]);
    // Magic, format version, cipher suite, geometry and root key id say the
    // reader cannot understand the bytes; everything else is a failed binding.
    const unsupported = AppErrorCode.privateFileFormatUnsupported;
    const forged = AppErrorCode.privateFileAuthenticationFailed;
    final positions = <int, String>{
      0: unsupported,
      4: unsupported,
      5: unsupported,
      6: unsupported,
      8: unsupported,
      24: unsupported,
      12: forged,
      20: forged,
      28: forged,
      44: forged,
      52: forged,
      64: forged,
      65: forged,
      66: forged,
      68: forged,
      72: forged,
      76: forged,
      80: forged,
      83: forged,
      bytes.length - 1: forged,
    };
    for (final entry in positions.entries) {
      final changed = Uint8List.fromList(bytes)..[entry.key] ^= 1;
      await expectLater(
        codec.verify(binding: _binding(3), source: _stream(changed)),
        _throwsCode(entry.value),
        reason: 'offset ${entry.key}',
      );
    }
  });
  test(
    'rejects every truncation and trailing records including empty object',
    () async {
      for (final plain in [
        <int>[],
        [1, 2, 3],
      ]) {
        final bytes = await _write(codec, plain);
        for (var length = 0; length < bytes.length; length++) {
          await expectLater(
            codec.verify(
              binding: _binding(plain.length),
              source: _stream(bytes.sublist(0, length)),
            ),
            _throwsCode(AppErrorCode.privateFileEnvelopeTruncated),
            reason: 'truncated to $length',
          );
        }
        await expectLater(
          codec.verify(
            binding: _binding(plain.length),
            source: _stream([...bytes, 0]),
          ),
          _throwsCode(AppErrorCode.privateFileEnvelopeTrailingData),
        );
        await expectLater(
          codec.verify(
            binding: _binding(plain.length),
            source: _stream([...bytes, ...bytes.sublist(64)]),
          ),
          _throwsCode(AppErrorCode.privateFileEnvelopeTrailingData),
        );
      }
    },
  );
  test('rejects reordered and duplicated data records', () async {
    final plain = List<int>.filled(262145, 7);
    final bytes = await _write(codec, plain);
    const endFirst = 64 + 16 + 262144 + 16;
    const endSecond = endFirst + 16 + 1 + 16;
    final header = bytes.sublist(0, 64);
    final first = bytes.sublist(64, endFirst);
    final second = bytes.sublist(endFirst, endSecond);
    final finalRecord = bytes.sublist(endSecond);
    for (final changed in [
      [...header, ...second, ...first, ...finalRecord],
      [...header, ...first, ...first, ...finalRecord],
    ]) {
      await expectLater(
        codec.verify(binding: _binding(plain.length), source: _stream(changed)),
        _throwsCode(AppErrorCode.privateFileAuthenticationFailed),
      );
    }
  });
  test(
    'rejects missing keys, incorrect source length and unbounded chunks',
    () async {
      final unavailable = PrivateFileEnvelope(
        keys: PrivateFileKeys(readRoot: (_) async => null),
      );
      await expectLater(
        unavailable.write(
          binding: _binding(0),
          source: const Stream.empty(),
          append: (_) async {},
        ),
        _throwsCode(AppErrorCode.privateFileKeyUnavailable),
      );
      // A short source truncates the object; a long one is trailing data.
      final shortAndLong = <List<int>, String>{
        <int>[]: AppErrorCode.privateFileEnvelopeTruncated,
        [1, 2]: AppErrorCode.privateFileEnvelopeTrailingData,
      };
      for (final entry in shortAndLong.entries) {
        await expectLater(
          codec.write(
            binding: _binding(1),
            source: _stream(entry.key),
            append: (_) async {},
          ),
          _throwsCode(entry.value),
        );
      }
      await expectLater(
        codec.write(
          binding: _binding(262145),
          source: Stream.value(List.filled(262145, 0)),
          append: (_) async {},
        ),
        _throwsCode(AppErrorCode.privateFileSourceChunkTooLarge),
      );
    },
  );
  test(
    'owner roots and every binding dimension separate derived keys',
    () async {
      final reads = <LocalDataIdentity>[];
      final keys = PrivateFileKeys(
        readRoot: (owner) async {
          reads.add(owner);
          return _root;
        },
      );
      final bindings = [
        _binding(0),
        _binding(0, owner: LocalDataIdentity.authenticated('one')),
        _binding(0, owner: LocalDataIdentity.authenticated('two')),
        _binding(0, id: 'different'),
        _binding(0, revision: 2),
      ];
      final derived = <String>{};
      for (final binding in bindings) {
        await keys.withKey(binding, Uint8List(16), (key) async {
          derived.add((await key.extractBytes()).join(','));
        });
      }
      expect(derived.length, bindings.length);
      expect(reads, bindings.map((binding) => binding.owner).toList());
    },
  );
  test(
    'sink failure cancels its source subscription and cannot yield a proof',
    () async {
      var cancelled = false;
      final source = StreamController<List<int>>(
        onCancel: () {
          cancelled = true;
        },
      );
      source.add([1]);
      var writes = 0;
      await expectLater(
        codec.write(
          binding: _binding(1),
          source: source.stream,
          append: (_) async {
            writes++;
            if (writes == 2) throw StateError('synthetic sink failure');
          },
        ),
        throwsStateError,
      );
      expect(cancelled, isTrue);
      await source.close();
    },
  );
  test('scoped key is destroyed after success and failure', () async {
    final keys = PrivateFileKeys(readRoot: (_) async => _root);
    for (final fail in [false, true]) {
      late SecretKeyData captured;
      late List<int> view;
      final operation = keys.withKey(_binding(0), Uint8List(16), (key) async {
        captured = key as SecretKeyData;
        view = await key.extractBytes();
        expect(view.any((byte) => byte != 0), isTrue);
        if (fail) throw StateError('synthetic sink failure');
      });
      if (fail) {
        await expectLater(operation, throwsStateError);
      } else {
        await operation;
      }
      // The key owns an overwrite-on-destroy buffer, so destruction both
      // zeroes it and makes every view of it unreadable.
      expect(captured.hasBeenDestroyed, isTrue);
      await expectLater(captured.extractBytes(), throwsStateError);
      expect(() => view[0], throwsStateError);
    }
  });
  test('pins the envelope framing so a copy of it cannot drift', () async {
    // The framing deliberately mirrors the Hermes media codec. Until the two
    // are unified, these bytes are the contract: header, then one record per
    // chunk, then the authenticated terminal digest record.
    const plainLength = 262145;
    const dataRecord = 16 + 262144 + 16;
    const tailRecord = 16 + 1 + 16;
    const digestRecord = 16 + 32 + 16;
    final bytes = await _write(codec, List<int>.filled(plainLength, 7));
    expect(bytes.length, 64 + dataRecord + tailRecord + digestRecord);
    final framing = BytesBuilder()
      // Salt and nonce prefix are fresh per attempt, so only their span is
      // pinned here; their freshness has its own test.
      ..add(Uint8List.fromList(bytes.sublist(0, 64))..fillRange(28, 52, 0))
      ..add(bytes.sublist(64, 80))
      ..add(bytes.sublist(64 + dataRecord, 64 + dataRecord + 16))
      ..add(
        bytes.sublist(
          64 + dataRecord + tailRecord,
          64 + dataRecord + tailRecord + 16,
        ),
      );
    expect(
      _hex(framing.takeBytes()),
      '5543504601010040000400000000000000040001000000020000000100000000'
      '0000000000000000000000000000000000000000000000000000000000000000'
      '0001001000000000000400000004001000010010000000010000000100000011'
      '01010010000000020000002000000030',
    );
  });
}
