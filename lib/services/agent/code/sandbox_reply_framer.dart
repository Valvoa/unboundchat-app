// SPDX-License-Identifier: MIT
/// Incremental framing of the sandbox's existing newline-delimited byte stream.
/// Input chunks belong to this framer until their bytes have been consumed.
/// UTF8 and JSON decoding remain the caller's responsibility.
class SandboxReplyFramer {
  /// Defaults to 16 MiB; callers may supply their existing envelope bound.
  SandboxReplyFramer({this.maxBufferedBytes = 16 * 1024 * 1024});

  /// Unread-byte cap checked against the whole incoming chunk before dispatch.
  final int maxBufferedBytes;
  final _chunks = <List<int>>[];
  int _bytes = 0;
  int _start = 0;
  int _chunk = 0;
  int _offset = 0;

  /// Retains a whole transport chunk before any of its lines are dispatched.
  void add(List<int> bytes) {
    if (_bytes + bytes.length > maxBufferedBytes) {
      throw const FormatException('Sandbox reply too large');
    }
    _bytes += bytes.length;
    if (bytes.isNotEmpty) _chunks.add(bytes);
  }

  /// Returns one complete line, scanning each newly received byte once.
  List<int>? takeLine() {
    while (_chunk < _chunks.length) {
      final current = _chunks[_chunk];
      while (_offset < current.length) {
        if (current[_offset++] != 10) continue;
        final line = <int>[];
        for (var i = 0; i <= _chunk; i++) {
          final part = _chunks[i];
          final start = i == 0 ? _start : 0;
          final end = i == _chunk ? _offset - 1 : part.length;
          for (var j = start; j < end; j++) {
            line.add(part[j]);
          }
        }
        _bytes -= line.length + 1;
        _chunks.removeRange(0, _chunk);
        _chunk = 0;
        _start = _offset;
        if (_start == _chunks.first.length) {
          _chunks.removeAt(0);
          _start = 0;
          _offset = 0;
        }
        return line;
      }
      _chunk++;
      _offset = 0;
    }
    return null;
  }
}
