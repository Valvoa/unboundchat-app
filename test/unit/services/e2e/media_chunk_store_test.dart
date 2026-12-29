// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_media.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  MediaChunkStore store() => MediaChunkStore(
    SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    ),
  );
  test(
    'restart resends exact media bytes and refuses changed bytes under a nonce',
    () async {
      final f = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final manifest = protocolMap(f['media']['manifest']);
      final plain = List.generate(65536, (i) => i % 251);
      final sealed = await store().seal(manifest, 0, plain);
      expect(hex(sealed), f['media']['ciphertexts'][0]);
      expect(await store().seal(manifest, 0, plain), sealed);
      await expectLater(
        store().seal(manifest, 0, [1, ...plain.skip(1)]),
        throwsFormatException,
      );
      await expectLater(
        store().seal({...manifest, 'file_id': 'ff' * 16}, 0, plain),
        throwsFormatException,
      );
    },
  );

  test(
    'seals four chunks in one write and reproduces sequential output',
    () async {
      final manifest = _batchManifest();
      final plains = [
        for (var i = 0; i < 4; i++) List.filled(i == 3 ? 17 : 65536, i),
      ];
      final batchStorage = _CountingStorage();
      final batchStore = _batchStore(batchStorage);
      final sequentialStorage = _CountingStorage();
      final sequentialStore = _batchStore(sequentialStorage);
      final sealed = await batchStore.sealRange(manifest, 0, plains);
      final sequential = [
        for (var i = 0; i < plains.length; i++)
          await sequentialStore.seal(manifest, i, plains[i]),
      ];
      expect(sealed, sequential);
      expect(batchStorage.writes, 1);
      expect(sequentialStorage.writes, plains.length);
      expect(await batchStore.sealRange(manifest, 0, plains), sealed);
      expect(batchStorage.writes, 1);
    },
  );

  test('a later nonce conflict leaves the entire batch uncommitted', () async {
    final storage = _CountingStorage();
    final chunks = _batchStore(storage);
    final manifest = _batchManifest();
    await chunks.seal(manifest, 3, List.filled(17, 3));
    final before = storage.record;

    await expectLater(
      chunks.sealRange(manifest, 2, [
        List.filled(65536, 2),
        List.filled(17, 4),
      ]),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'protocol code',
          'idempotency_conflict',
        ),
      ),
    );
    expect(storage.writes, 1);
    expect(storage.record, before);
  });

  test(
    'forget erases every chunk commitment of one manifest and no other',
    () async {
      final chunks = store();
      final first = _vectorManifest();
      // Receipt identities derive from the key and nonce prefix only.
      final second = {...first, 'file_id': '5c' * 16, 'key': '48' * 32};
      final plain = List.generate(65536, (i) => i % 251);
      final kept = await chunks.seal(second, 0, plain);
      final secondOnly = await _seals(chunks.store);
      await chunks.seal(first, 0, plain);
      await chunks.seal(first, 1, [1, 2, 3]);
      expect(await _seals(chunks.store), hasLength(3));

      await chunks.store.transaction(
        (state) => MediaChunkStore.forget(state, first),
      );

      expect(await _seals(chunks.store), secondOnly);
      // The surviving receipt still reproduces and still refuses changes.
      expect(await chunks.seal(second, 0, plain), kept);
      await expectLater(
        chunks.seal(second, 0, [1, ...plain.skip(1)]),
        throwsFormatException,
      );
      // The first manifest's commitments are gone: other bytes seal again.
      await chunks.seal(first, 1, [4, 5, 6]);
      expect(await _seals(chunks.store), hasLength(2));

      await chunks.store.transaction((state) async {
        await MediaChunkStore.forget(state, first);
        await MediaChunkStore.forget(state, second);
        expect(state.containsKey('mediaSeals'), isFalse);
      });
      await expectLater(
        chunks.store.transaction(
          (state) => MediaChunkStore.forget(state, {...first, 'chunks': 3}),
        ),
        throwsFormatException,
      );
    },
  );

  test('retire erases one upload and its commitments in one write', () async {
    final storage = _CountingStorage();
    final chunks = _batchStore(storage);
    final first = _vectorManifest();
    final second = {...first, 'file_id': '5c' * 16, 'key': '48' * 32};
    final retired = 'aa' * 16;
    final kept = 'bb' * 16;
    await chunks.store.transaction((state) async {
      state['mediaUploads'] = {
        retired: {'mediaActionId': retired, 'manifest': first},
        kept: {'mediaActionId': kept, 'manifest': second},
      };
    });
    await chunks.seal(second, 0, List.filled(65536, 2));
    final secondOnly = await _seals(chunks.store);
    await chunks.sealRange(first, 0, [
      List.filled(65536, 1),
      [1, 2, 3],
    ]);
    final writes = storage.writes;

    await HermesE2eMedia.retire(chunks.store, 'cc' * 16);
    expect(storage.writes, writes);

    await HermesE2eMedia.retire(chunks.store, retired);
    expect(storage.writes, writes + 1);
    final state = await chunks.store.transaction((state) async => state);
    expect(protocolMap(state['mediaUploads']).keys, [kept]);
    expect(state['mediaSeals'], secondOnly);
    await chunks.seal(first, 1, [4, 5, 6]);
  });
}

Future<Map<String, dynamic>> _seals(SecureProtocolStore store) => store
    .transaction((state) async => {...protocolMap(state['mediaSeals'] ?? {})});

Map<String, dynamic> _vectorManifest() => protocolMap(
  protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  )['media']['manifest'],
);

Map<String, dynamic> _batchManifest() => {
  ..._vectorManifest(),
  'size': 3 * 65536 + 17,
  'chunks': 4,
};

MediaChunkStore _batchStore(FlutterSecureStorage storage) => MediaChunkStore(
  SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    storage: storage,
    requireCurrent: () {},
  ),
);

class _CountingStorage extends FlutterSecureStorage {
  int writes = 0;
  String? record;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => record;

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    writes++;
    record = value;
  }
}
