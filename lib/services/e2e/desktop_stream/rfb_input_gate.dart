// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import '../protocol/protocol.dart' show protocolFail;
import 'desktop_protocol.dart';

/// Frames client bytes before encryption. Partial messages never gain a grant.
final class DesktopInputGate {
  DesktopInputGate(this.permit);
  final int? Function() permit;
  List<int> _buffer = [];
  int _handshake = 14;
  int? _generation;

  List<int> feed(List<int> chunk) {
    if (chunk.length > desktopChunkLimit ||
        chunk.length + _buffer.length > desktopQueueLimit) {
      protocolFail('rfb_limit');
    }
    if (_buffer.isEmpty) _generation = permit();
    if (_generation != permit()) _generation = null;
    _buffer.addAll(chunk);
    final out = <int>[];
    if (_handshake > 0) {
      final n = _handshake < _buffer.length ? _handshake : _buffer.length;
      final head = _take(n);
      const version = [82, 70, 66, 32, 48, 48, 51, 46, 48, 48, 56, 10];
      final offset = 14 - _handshake;
      for (var i = 0; i < n; i++) {
        final position = offset + i;
        if (position < 12 && head[i] != version[position] ||
            position == 12 && head[i] != 1) {
          protocolFail('rfb_security');
        }
      }
      _handshake -= n;
      if (_handshake == 0 && n > 0) head[n - 1] = 1;
      out.addAll(head);
    }
    while (_handshake == 0 && _buffer.isNotEmpty) {
      final length = _length();
      if (length == null || _buffer.length < length) break;
      final message = _take(length), type = message[0];
      final data = ByteData.sublistView(Uint8List.fromList(message));
      final input = [4, 5, 6, 251, 255].contains(type);
      if (type == 0 && message[4] != 32) protocolFail('rfb_format');
      if (type == 251 &&
          (data.getUint16(2) > 4096 || data.getUint16(4) > 4096)) {
        protocolFail('rfb_resolution');
      }
      if (type == 2) {
        final encodings = <int>[];
        for (var i = 4; i < message.length; i += 4) {
          if ([0, 1, -223, -224].contains(data.getInt32(i))) {
            encodings.addAll(message.sublist(i, i + 4));
          }
        }
        final n = encodings.length ~/ 4;
        out.addAll([2, 0, n >> 8, n & 255, ...encodings]);
      } else if (type != 6 &&
          (!input || _generation != null && _generation == permit())) {
        out.addAll(message);
      }
      message.fillRange(0, message.length, 0);
      _generation = permit();
    }
    return out;
  }

  List<int> _take(int n) {
    final value = _buffer.sublist(0, n);
    _buffer.fillRange(0, n, 0);
    _buffer = _buffer.sublist(n);
    return value;
  }

  int? _length() {
    final b = _buffer, t = b[0];
    final data = ByteData.sublistView(Uint8List.fromList(b));
    const fixed = {0: 20, 3: 10, 4: 8, 5: 6, 150: 10, 255: 12};
    if (fixed.containsKey(t)) return fixed[t];
    if (t == 2) return b.length < 4 ? null : 4 + 4 * data.getUint16(2);
    if (t == 6) {
      if (b.length < 8) return null;
      final length = data.getInt32(4).abs();
      if (length > 262144) protocolFail('rfb_clipboard_limit');
      return 8 + length;
    }
    if (t == 248) return b.length < 9 ? null : 9 + b[8];
    if (t == 251) return b.length < 8 ? null : 8 + 16 * b[6];
    protocolFail('rfb_unknown_message');
  }

  void destroy() {
    _buffer.fillRange(0, _buffer.length, 0);
    _buffer = [];
    _generation = null;
  }
}
