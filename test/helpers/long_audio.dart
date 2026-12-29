// SPDX-License-Identifier: MIT
import 'dart:typed_data';

/// Silent, reservoir-free MPEG-1 layer III: 48 kHz, mono, 128 kbps.
/// Each frame is 384 bytes and 1,152 samples (exactly 24 ms).
Uint8List fiveMinuteMp3({bool id3 = true, bool seekIndex = false}) {
  final offset = id3 ? 10 : 0;
  final bytes = Uint8List(offset + 12500 * 384);
  if (id3) bytes.setAll(0, [73, 68, 51, 4, 0, 0, 0, 0, 0, 0]);
  for (var at = offset; at < bytes.length; at += 384) {
    bytes.setAll(at, [0xff, 0xfb, 0x94, 0xc0]);
    // Side-info declares no coded samples. This ancillary byte identifies
    // each minute without changing the decoded silence.
    bytes[at + 383] = (at - offset) ~/ 960000 + 1;
  }
  if (seekIndex) {
    final at = offset + 21;
    bytes.setAll(at, 'Info'.codeUnits);
    final data = ByteData.sublistView(bytes);
    data.setUint32(at + 4, 3);
    data.setUint32(at + 8, 12500);
    data.setUint32(at + 12, 12500 * 384);
  }
  return bytes;
}

/// A media timing box, enough to exercise the offline M4A/container route.
Uint8List timedM4a(int seconds) {
  List<int> box(String name, List<int> payload) {
    final bytes = Uint8List(payload.length + 8);
    ByteData.sublistView(bytes).setUint32(0, bytes.length);
    bytes.setAll(4, name.codeUnits);
    bytes.setAll(8, payload);
    return bytes;
  }

  final media = Uint8List(24);
  final data = ByteData.sublistView(media);
  data.setUint32(12, 48000);
  data.setUint32(16, seconds * 48000);
  return Uint8List.fromList(
    box('moov', box('trak', box('mdia', box('mdhd', media)))),
  );
}
