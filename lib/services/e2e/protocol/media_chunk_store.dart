// SPDX-License-Identifier: MIT
import 'protocol.dart';

/// Persists compact nonce commitments. Identical plaintext reproduces exact bytes.
/// A changed retry is refused before encryption; ciphertext need not fill Keychain.
final class MediaChunkStore {
  MediaChunkStore(this.store);
  final SecureProtocolStore store;

  Future<List<int>> seal(
    Map<String, dynamic> manifest,
    int index,
    List<int> plain,
  ) async => (await sealRange(manifest, index, [plain])).single;

  /// Seals consecutive chunks in order and commits their receipts before
  /// returning any ciphertext.
  Future<List<List<int>>> sealRange(
    Map<String, dynamic> manifest,
    int startIndex,
    List<List<int>> plains,
  ) => store.transaction((state) async {
    validateMediaManifest(manifest);
    if (manifest['binding'] != store.binding || plains.isEmpty) {
      protocolFail('invalid_shape');
    }
    return [
      for (var offset = 0; offset < plains.length; offset++)
        await _sealChunk(state, manifest, startIndex + offset, plains[offset]),
    ];
  });

  Future<List<int>> _sealChunk(
    Map<String, dynamic> state,
    Map<String, dynamic> manifest,
    int index,
    List<int> plain,
  ) async {
    mediaNonce(manifest, index);
    if (plain.length > 65536) protocolFail('limit_exceeded');
    final identity = await _identity(manifest, index);
    final fingerprint = hex(await sha256([...canonical(manifest), ...plain]));
    final receipts = protocolMap(state['mediaSeals'] ?? <String, dynamic>{});
    final old = receipts[identity];
    if (old != null) {
      if (old['fingerprint'] != fingerprint) {
        protocolFail('idempotency_conflict');
      }
      return mediaSeal(manifest, index, plain);
    }
    final sealed = await mediaSeal(manifest, index, plain);
    receipts[identity] = {'fingerprint': fingerprint};
    state['mediaSeals'] = receipts;
    return sealed;
  }

  static Future<String> _identity(
    Map<String, dynamic> manifest,
    int index,
  ) async => hex(
    await sha256([
      ...unhex(manifest['key']),
      ...unhex(manifest['nonce_prefix']),
      ...u32(index),
    ]),
  );

  /// Erases every chunk commitment of [manifest] inside the caller's
  /// transaction. Only for an upload whose file key is erased with it: a
  /// forgotten commitment no longer refuses changed bytes under its nonce.
  static Future<void> forget(
    Map<String, dynamic> state,
    Map<String, dynamic> manifest,
  ) async {
    validateMediaManifest(manifest);
    final saved = state['mediaSeals'];
    if (saved == null) return;
    final receipts = protocolMap(saved);
    for (var index = 0; index < manifest['chunks']; index++) {
      receipts.remove(await _identity(manifest, index));
    }
    if (receipts.isEmpty) {
      state.remove('mediaSeals');
    } else {
      state['mediaSeals'] = receipts;
    }
  }
}
