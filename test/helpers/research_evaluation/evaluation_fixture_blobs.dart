// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

const fixtureBlobSeedLimit = 128;
const fixtureBlobByteLimit = 8 * 1024 * 1024;
const fixtureUniqueBlobByteLimit = 32 * 1024 * 1024;

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// Packaging only: expand fixed sibling blobs before ordinary task validation.
/// No seed path, URL or manifest-provided host path participates in file lookup.
Future<Map<String, Object?>> resolveEvaluationFixtureBlobs(
  Map<String, Object?> task,
  File manifest,
) async {
  final seeds = task['seed_files'] ?? const <Object?>[];
  if (seeds is! List || seeds.length > fixtureBlobSeedLimit) {
    throw const FormatException('fixture_blob_seed_count');
  }
  final references = <String>{};
  const fields = {'path', 'mime_type', 'content_blob_sha256', 'sha256'};
  for (final seed in seeds) {
    if (seed is! Map) {
      throw const FormatException('fixture_blob_seed_shape');
    }
    if (!seed.containsKey('content_blob_sha256')) continue;
    final digest = seed['content_blob_sha256'];
    if (digest is! String ||
        digest.length != 64 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        seed['sha256'] != digest ||
        seed.keys.any((key) => !fields.contains(key)) ||
        seed['path'] is! String) {
      throw const FormatException('fixture_blob_reference');
    }
    references.add(digest);
  }
  final anchor = await manifest.absolute.parent.resolveSymbolicLinks();
  final directory = Directory('$anchor/blobs');
  if (references.isNotEmpty) {
    var checked = directory;
    while (true) {
      if (await FileSystemEntity.type(checked.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const FormatException('fixture_blob_directory');
      }
      final parent = checked.parent;
      if (parent.path == checked.path) break;
      checked = parent;
    }
  }

  final blobs = <String, List<int>>{};
  var total = 0;
  for (final digest in references) {
    final file = File('${directory.path}/$digest');
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException('fixture_blob_file');
    }
    final available = fixtureUniqueBlobByteLimit - total;
    final bound = available < fixtureBlobByteLimit
        ? available
        : fixtureBlobByteLimit;
    final length = await file.length();
    if (length > bound) {
      throw const FormatException('fixture_blob_size_or_total');
    }
    final output = _DigestSink();
    final hasher = sha256.startChunkedConversion(output);
    final bytes = <int>[];
    final reader = await file.open();
    try {
      while (true) {
        final chunk = await reader.read(65536);
        if (chunk.isEmpty) break;
        if (bytes.length + chunk.length > bound) {
          throw const FormatException('fixture_blob_size_or_total');
        }
        bytes.addAll(chunk);
        hasher.add(chunk);
      }
    } finally {
      await reader.close();
      hasher.close();
    }
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        output.value.toString() != digest) {
      throw const FormatException('fixture_blob_sha256_or_file');
    }
    blobs[digest] = bytes;
    total += bytes.length;
  }
  final resolved = (jsonDecode(jsonEncode(task)) as Map)
      .cast<String, Object?>();
  for (final seed
      in (resolved['seed_files'] as List? ?? const []).cast<Map>()) {
    if (!seed.containsKey('content_blob_sha256')) continue;
    final digest = seed.remove('content_blob_sha256') as String;
    seed['content_base64'] = base64Encode(blobs[digest]!);
  }
  return resolved;
}
