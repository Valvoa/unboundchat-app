// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import '../../../core/errors/exceptions.dart';
import '../../../core/storage/private_file_store.dart';

/// Record payload bound shared by the envelope framing and its worker.
const privateFileChunkBytes = 256 * 1024;

/// Exact-length reader over a caller supplied byte stream.
///
/// Internal to the private-file codec seam; it is library-public only so the
/// cancellation contract can be tested directly. The framing it serves
/// intentionally mirrors the Hermes media codec, so this reader deliberately
/// keeps the same cancellation semantics as `_MediaBytes`: [cancel] is
/// idempotent (the underlying cancellation is memoised) and any read racing a
/// cancellation fails instead of returning bytes from a dead subscription.
final class PrivateFileBytes {
  PrivateFileBytes(Stream<List<int>> source) : _input = StreamIterator(source);
  final StreamIterator<List<int>> _input;
  List<int> _chunk = const [];
  int _offset = 0;
  bool _cancelled = false;
  Future<void>? _cancellation;

  Future<void> cancel() {
    _cancelled = true;
    _chunk = const [];
    _offset = 0;
    return _cancellation ??= _input.cancel();
  }

  /// Reads exactly [length] bytes, or returns null at a record boundary when
  /// [allowEof] is set. A partially filled buffer is zeroed before it is
  /// discarded so no plaintext or ciphertext fragment survives a failure.
  Future<Uint8List?> read(int length, {bool allowEof = false}) async {
    final result = Uint8List(length);
    var complete = false;
    try {
      var position = 0;
      while (position < length) {
        if (_cancelled) {
          throw const PrivateFileException(
            AppErrorCode.privateFileSourceCancelled,
          );
        }
        if (_offset == _chunk.length) {
          if (!await _input.moveNext()) {
            if (position == 0 && allowEof) return null;
            throw const PrivateFileException(
              AppErrorCode.privateFileEnvelopeTruncated,
            );
          }
          _chunk = _input.current;
          _offset = 0;
          if (_chunk.length > privateFileChunkBytes) {
            throw const PrivateFileException(
              AppErrorCode.privateFileSourceChunkTooLarge,
            );
          }
          if (_chunk.isEmpty) continue;
        }
        final count = min(length - position, _chunk.length - _offset);
        result.setRange(position, position + count, _chunk, _offset);
        _offset += count;
        position += count;
      }
      complete = true;
      return result;
    } finally {
      if (!complete) result.fillRange(0, result.length, 0);
    }
  }
}
