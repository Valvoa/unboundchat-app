// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import '../protocol/protocol.dart' show protocolFail;
import 'desktop_protocol.dart';

/// Streaming server filter. Clipboard never reaches JavaScript or its events.
final class DesktopOutputGate {
  List<int> _buffer = [];
  String _state = 'version';
  int _remaining = 0, _rectangles = 0;
  bool _skip = false;

  List<int> feed(List<int> chunk) {
    if (chunk.length > desktopChunkLimit ||
        chunk.length + _buffer.length > desktopQueueLimit) {
      protocolFail('rfb_limit');
    }
    _buffer.addAll(chunk);
    final out = <int>[];
    List<int> take(int n, {bool emit = true}) {
      final bytes = _buffer.sublist(0, n);
      _buffer.fillRange(0, n, 0);
      _buffer = _buffer.sublist(n);
      if (emit) out.addAll(bytes);
      return bytes;
    }

    while (true) {
      if (_remaining > 0) {
        final n = _remaining < _buffer.length ? _remaining : _buffer.length;
        if (n == 0) break;
        take(n, emit: !_skip);
        _remaining -= n;
        if (_remaining > 0) break;
        _skip = false;
        continue;
      }
      final b = _buffer;
      final view = ByteData.sublistView(Uint8List.fromList(b));
      if (_state == 'version') {
        if (b.length < 12) break;
        if (ascii.decode(b.sublist(0, 12)) != 'RFB 003.008\n') {
          protocolFail('rfb_version');
        }
        take(12);
        _state = 'security';
      } else if (_state == 'security') {
        if (b.isEmpty) break;
        final n = b[0];
        if (n == 0 || n > 16) protocolFail('rfb_security');
        if (b.length < n + 1) break;
        if (!b.sublist(1, n + 1).contains(1)) protocolFail('rfb_security');
        // Never expose optional RFB password/auth paths to the renderer.
        take(n + 1, emit: false);
        out.addAll([1, 1]);
        _state = 'result';
      } else if (_state == 'result') {
        if (b.length < 4) break;
        if (view.getUint32(0) != 0) protocolFail('rfb_security');
        take(4);
        _state = 'init';
      } else if (_state == 'init') {
        if (b.length < 24) break;
        if (b[4] != 32 || view.getUint32(20) > 4096) protocolFail('rfb_format');
        if (view.getUint16(0) == 0 ||
            view.getUint16(2) == 0 ||
            view.getUint16(0) > 4096 ||
            view.getUint16(2) > 4096) {
          protocolFail('rfb_resolution');
        }
        _remaining = view.getUint32(20);
        take(24);
        _state = 'message';
      } else if (_state == 'rectangle') {
        if (_rectangles == 0) {
          _state = 'message';
          continue;
        }
        if (b.length < 12) break;
        final width = view.getUint16(4), height = view.getUint16(6);
        final encoding = view.getInt32(8);
        if (width > 4096 || height > 4096) protocolFail('rfb_resolution');
        if (encoding == 0) {
          _remaining = width * height * 4;
        } else if (encoding == 1) {
          _remaining = 4;
        } else if (encoding == -224) {
          _rectangles = 1;
        } else if (encoding != -223) {
          protocolFail('rfb_encoding');
        }
        take(12);
        _rectangles--;
      } else {
        if (b.isEmpty) break;
        if (b[0] == 0) {
          if (b.length < 4) break;
          _rectangles = view.getUint16(2);
          take(4);
          _state = 'rectangle';
        } else if (b[0] == 2 || b[0] == 150) {
          take(1);
        } else if (b[0] == 3) {
          if (b.length < 8) break;
          final length = view.getInt32(4).abs();
          if (length > 262144) protocolFail('rfb_clipboard_limit');
          take(8, emit: false);
          _remaining = length;
          _skip = length > 0;
        } else if (b[0] == 248) {
          if (b.length < 9) break;
          final n = 9 + b[8];
          if (b.length < n) break;
          take(n);
        } else {
          protocolFail('rfb_unknown_message');
        }
      }
    }
    return out;
  }

  void destroy() {
    _buffer.fillRange(0, _buffer.length, 0);
    _buffer = [];
  }
}
