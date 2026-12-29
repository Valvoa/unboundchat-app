// SPDX-License-Identifier: MIT
import '../e2e/protocol/protocol.dart';
import 'hermes_e2e_gateway.dart';
import 'hermes_e2e_mailbox.dart';

/// Leading pieces the relay confirmed per upload, kept in memory only. A
/// retry resumes after them only for the same file, epoch and recipients on
/// a reservation young enough to still be live. Any other case, a restart or
/// an unrelated failure sends every piece again; sealing reproduces the same
/// bytes, so the relay accepts them as repeats.
final class HermesMediaUploadProgress {
  HermesMediaUploadProgress(this._now);

  /// Monotonic milliseconds.
  final int Function() _now;

  /// Far inside the relay's shortest reservation lifetime of one day.
  static const _resumeWindow = Duration(hours: 12);
  final _uploads =
      <String, ({String reservation, int reservedAt, int confirmed})>{};

  int _resumeAt(String actionId, String reservation) {
    final saved = _uploads[actionId];
    if (saved != null &&
        saved.reservation == reservation &&
        _now() - saved.reservedAt < _resumeWindow.inMilliseconds) {
      return saved.confirmed;
    }
    _uploads[actionId] = (
      reservation: reservation,
      reservedAt: _now(),
      confirmed: 0,
    );
    return 0;
  }

  void _confirmed(String actionId, int pieces) {
    final saved = _uploads[actionId]!;
    _uploads[actionId] = (
      reservation: saved.reservation,
      reservedAt: saved.reservedAt,
      confirmed: pieces,
    );
  }
}

/// Upload authority, manifest keys and immutable retries stay in protected state.
final class HermesE2eMedia {
  HermesE2eMedia(this.gateway, {this.progress});
  final HermesE2eGateway gateway;

  /// Resumes an upload a refused piece interrupted; null starts at piece 0.
  final HermesMediaUploadProgress? progress;
  static const _sealBatchSize = 16;

  Future<Map<String, dynamic>> upload({
    required String actionId,
    required Map<String, dynamic> intent,
    required List<int> bytes,
  }) async {
    requireHex(actionId, 16);
    if (bytes.isEmpty ||
        bytes.length > 25 * 1024 * 1024 ||
        bytes.length != intent['size'] ||
        hex(await sha256(bytes)) != intent['declaredSha256']) {
      protocolFail('invalid_shape');
    }
    final store = gateway.transport.protocol.store;
    final input = await store.transaction((s) async {
      final uploads = protocolMap(s['mediaUploads'] ?? <String, dynamic>{});
      final saved = uploads[actionId];
      if (saved != null) {
        if (canonicalString(saved['intent']) != canonicalString(intent)) {
          protocolFail('idempotency_conflict');
        }
        if (saved['manifest']['epoch'] != s['list']['body']['epoch']) {
          protocolFail('stale_epoch');
        }
        return protocolMap(saved);
      }
      final manifest = <String, dynamic>{
        'v': 1,
        'binding': store.binding,
        'epoch': s['list']['body']['epoch'],
        'file_id': hex(randomBytes(16)),
        'key': hex(randomBytes(32)),
        'nonce_prefix': hex(randomBytes(8)),
        'size': bytes.length,
        'chunk_size': 65536,
        'chunks': (bytes.length + 65535) ~/ 65536,
        'sha256': intent['declaredSha256'],
        'filename': intent['filename'],
        'mime': intent['mime'],
      };
      validateMediaManifest(manifest);
      final input = <String, dynamic>{
        'mediaActionId': actionId,
        'intent': intent,
        'manifest': manifest,
      };
      uploads[actionId] = input;
      s['mediaUploads'] = uploads;
      return input;
    });
    final manifest = protocolMap(input['manifest']);
    final status = await gateway.request('media_intent', input);
    _requireStatus(status, input);
    if (status['state'] != 'committed') {
      final recipients = await gateway.reserveBlob(manifest);
      final first =
          progress?._resumeAt(
            actionId,
            canonicalString({
              'file_id': manifest['file_id'],
              'epoch': manifest['epoch'],
              'recipients': recipients,
            }),
          ) ??
          0;
      try {
        await _putPieces(manifest, bytes, actionId, first);
        final verified = await gateway.request('media_status', {
          'mediaActionId': actionId,
        });
        _requireStatus(verified, input);
        if (!['ready', 'committed'].contains(verified['state']) ||
            verified['verifiedSha256'] != manifest['sha256']) {
          protocolFail('media_incomplete');
        }
      } on HermesBlobRateLimited {
        // Confirmed pieces stay recorded for the retry after the wait.
        rethrow;
      } on Object {
        progress?._uploads.remove(actionId);
        rethrow;
      }
      progress?._uploads.remove(actionId);
    }
    return manifest;
  }

  Future<void> _putPieces(
    Map<String, dynamic> manifest,
    List<int> bytes,
    String actionId,
    int first,
  ) async {
    final chunks = MediaChunkStore(gateway.transport.protocol.store);
    for (
      var batchStart = first;
      batchStart < manifest['chunks'];
      batchStart += _sealBatchSize
    ) {
      final plains = <List<int>>[];
      for (
        var index = batchStart;
        index < manifest['chunks'] && plains.length < _sealBatchSize;
        index++
      ) {
        final start = index * 65536;
        final end = start + 65536 < bytes.length ? start + 65536 : bytes.length;
        plains.add(bytes.sublist(start, end));
      }
      final sealed = await chunks.sealRange(manifest, batchStart, plains);
      for (var offset = 0; offset < sealed.length; offset++) {
        await gateway.blob(
          'PUT',
          manifest['file_id'] as String,
          batchStart + offset,
          sealed: sealed[offset],
        );
        progress?._confirmed(actionId, batchStart + offset + 1);
      }
    }
  }

  /// Erases a settled upload's file key and its chunk commitments together.
  static Future<void> retire(SecureProtocolStore store, String actionId) =>
      store.transaction((state) async {
        final saved = state['mediaUploads'];
        if (saved == null) return;
        final uploads = protocolMap(saved);
        final upload = uploads.remove(actionId);
        if (upload == null) return;
        state['mediaUploads'] = uploads;
        await MediaChunkStore.forget(state, protocolMap(upload['manifest']));
      });

  void _requireStatus(Map<String, dynamic> status, Map<String, dynamic> input) {
    if (status['gatewayId'] != gateway.transport.protocol.store.binding ||
        status['mediaActionId'] != input['mediaActionId'] ||
        status['mediaId'] != input['manifest']['file_id'] ||
        canonicalString(status['uploadIntent']) !=
            canonicalString(input['intent'])) {
      protocolFail('forbidden');
    }
  }
}
