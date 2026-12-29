// SPDX-License-Identifier: MIT
part of 'protocol.dart';

/// Validates an encrypted-only manifest. Filename is display text, never a path.
void validateMediaManifest(Map<String, dynamic> m) {
  exact(m, [
    'v',
    'binding',
    'epoch',
    'file_id',
    'key',
    'nonce_prefix',
    'size',
    'chunk_size',
    'chunks',
    'sha256',
    'filename',
    'mime',
  ]);
  if (m['v'] != 1 || m['chunk_size'] != 65536) protocolFail('invalid_shape');
  requireBinding(m['binding']);
  requireInteger(m['epoch'], 1);
  requireInteger(m['size']);
  requireHex(m['file_id'], 16);
  requireHex(m['key'], 32);
  requireHex(m['nonce_prefix'], 8);
  requireHex(m['sha256'], 32);
  final size = m['size'] as int;
  if (size > 104857600 || m['chunks'] != max(1, (size + 65535) ~/ 65536)) {
    protocolFail('limit_exceeded');
  }
  if (m['filename'] is! String ||
      utf8.encode(m['filename']).length > 1024 ||
      m['mime'] is! String ||
      utf8.encode(m['mime']).length > 255 ||
      !RegExp(r'^[\x20-\x7e]+$').hasMatch(m['mime'])) {
    protocolFail('invalid_shape');
  }
  canonical(m);
}

List<int> mediaNonce(Map<String, dynamic> manifest, int index) {
  validateMediaManifest(manifest);
  requireInteger(index);
  if (index >= manifest['chunks']) protocolFail('invalid_shape');
  return [...unhex(manifest['nonce_prefix']), ...u32(index)];
}

List<int> _mediaAad(Map<String, dynamic> m, int index) => [
  ...domain('media'),
  ...canonical({
    'binding': m['binding'],
    'epoch': m['epoch'],
    'file_id': m['file_id'],
    'index': index,
    'chunks': m['chunks'],
    'size': m['size'],
  }),
];
int _chunkLength(Map<String, dynamic> m, int i) =>
    i == (m['chunks'] as int) - 1 ? (m['size'] as int) - i * 65536 : 65536;

Future<List<int>> mediaSeal(
  Map<String, dynamic> m,
  int index,
  List<int> plain,
) async {
  final nonce = mediaNonce(m, index);
  if (plain.length != _chunkLength(m, index)) protocolFail('invalid_shape');
  final padded = Uint8List(65536)..setAll(0, plain);
  return aesSeal(unhex(m['key']), nonce, _mediaAad(m, index), padded);
}

/// Private staging only. Use [VerifiedMedia.open] before any external release.
Future<List<int>> mediaOpen(
  Map<String, dynamic> m,
  int index,
  List<int> ct,
) async {
  final nonce = mediaNonce(m, index);
  if (ct.length != 65552) protocolFail('invalid_shape');
  final plain = await aesOpen(unhex(m['key']), nonce, _mediaAad(m, index), ct);
  final n = _chunkLength(m, index);
  if (plain.skip(n).any((v) => v != 0)) protocolFail('invalid_shape');
  return plain.sublist(0, n);
}

/// Complete authenticated media; no partial file is exposed by this boundary.
final class VerifiedMedia {
  VerifiedMedia._(this.bytes);
  final Uint8List bytes;

  static Future<VerifiedMedia> open(
    Map<String, dynamic> manifest,
    List<List<int>> chunks,
  ) async {
    validateMediaManifest(manifest);
    if (chunks.length != manifest['chunks']) protocolFail('invalid_shape');
    final result = Uint8List(manifest['size'] as int);
    try {
      for (var i = 0; i < chunks.length; i++) {
        result.setAll(i * 65536, await mediaOpen(manifest, i, chunks[i]));
      }
      if (hex(await sha256(result)) != manifest['sha256']) {
        protocolFail('invalid_shape');
      }
      return VerifiedMedia._(result);
    } on Object {
      result.fillRange(0, result.length, 0);
      rethrow;
    }
  }
}

void requireBinding(dynamic value) {
  if (value is! String ||
      !RegExp(r'^gw-[a-zA-Z0-9_-]{1,80}$').hasMatch(value)) {
    protocolFail('invalid_shape');
  }
}
