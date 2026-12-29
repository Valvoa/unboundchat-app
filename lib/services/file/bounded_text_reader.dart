// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

enum BoundedTextReadFailure { byteLimitExceeded, characterLimitExceeded }

/// A text file exceeded a configured read limit.
final class BoundedTextReadException implements Exception {
  const BoundedTextReadException(this.failure, this.limit);

  final BoundedTextReadFailure failure;
  final int limit;

  @override
  String toString() {
    return switch (failure) {
      BoundedTextReadFailure.byteLimitExceeded =>
        'Text file exceeds the $limit-byte read limit.',
      BoundedTextReadFailure.characterLimitExceeded =>
        'Text file exceeds the $limit-character read limit.',
    };
  }
}

/// Reads UTF-8 without buffering more than the configured byte or text limit.
Future<String> readBoundedTextFile(
  File file, {
  required int maxBytes,
  required int maxCharacters,
  bool allowMalformed = false,
}) async {
  if (maxBytes < 0) {
    throw ArgumentError.value(maxBytes, 'maxBytes', 'Must not be negative');
  }
  if (maxCharacters < 0) {
    throw ArgumentError.value(
      maxCharacters,
      'maxCharacters',
      'Must not be negative',
    );
  }

  var bytesRead = 0;
  final boundedBytes = file.openRead(0, maxBytes + 1).map((chunk) {
    bytesRead += chunk.length;
    if (bytesRead > maxBytes) {
      throw BoundedTextReadException(
        BoundedTextReadFailure.byteLimitExceeded,
        maxBytes,
      );
    }
    return chunk;
  });
  final text = StringBuffer();
  await for (final chunk in Utf8Decoder(
    allowMalformed: allowMalformed,
  ).bind(boundedBytes)) {
    if (text.length + chunk.length > maxCharacters) {
      throw BoundedTextReadException(
        BoundedTextReadFailure.characterLimitExceeded,
        maxCharacters,
      );
    }
    text.write(chunk);
  }
  return text.toString();
}
