// SPDX-License-Identifier: MIT
import 'dart:typed_data';

/// One complete encoded frame, with timing independent of bitrate padding.
class AudioFrame {
  const AudioFrame(this.start, this.end, this.seconds);
  final int start;
  final int end;
  final double seconds;
}

/// Shared bounded frame inspection for metadata and lossless byte slicing.
/// Invalid or incomplete frames fail closed; there is no sync-byte searching.
abstract final class AudioFrames {
  // More than ten minutes even at MPEG's shortest frame (384 / 48 kHz).
  // This also bounds AMR no-data frames, which can be just one byte each.
  static const _maxFrames = 100000;
  static List<AudioFrame>? read(Uint8List bytes, String format) {
    final reader = _FrameReader(bytes);
    return switch (format) {
      'mp3' => reader.mp3(),
      'aac' => reader.aac(),
      'amr' => reader.amr(),
      _ => null,
    };
  }
}

class _FrameReader {
  _FrameReader(this.bytes) : data = ByteData.sublistView(bytes);
  final Uint8List bytes;
  final ByteData data;
  bool tag(int at, String text) {
    if (at < 0 || at + text.length > bytes.length) return false;
    for (var i = 0; i < text.length; i++) {
      if (bytes[at + i] != text.codeUnitAt(i)) return false;
    }
    return true;
  }

  int u32(int at) => data.getUint32(at);
  int get afterId3 => tag(0, 'ID3') ? _id3End(0) ?? bytes.length : 0;

  int? _id3End(int at) {
    if (at + 10 > bytes.length ||
        bytes.sublist(at + 6, at + 10).any((byte) => byte > 127)) {
      return null;
    }
    final end =
        at +
        10 +
        (bytes[at + 6] << 21 |
            bytes[at + 7] << 14 |
            bytes[at + 8] << 7 |
            bytes[at + 9]) +
        (bytes[at + 5] & 0x10 == 0 ? 0 : 10);
    return end <= bytes.length ? end : null;
  }

  bool _trailingMetadata(int at) {
    // A tag marker alone cannot justify discarding the rest of a file.
    // Every omitted byte must belong to complete trailing metadata.
    for (var tags = 0; tags < 16 && at < bytes.length; tags++) {
      final remaining = bytes.length - at;
      if (tag(at, 'TAG+') && remaining >= 355 && tag(at + 227, 'TAG')) {
        at += 227;
      } else if (tag(at, 'TAG') && remaining >= 128) {
        at += 128;
      } else if (tag(at, 'ID3')) {
        final end = _id3End(at);
        if (end == null) return false;
        at = end;
      } else if (tag(at, 'APETAGEX') && remaining >= 32) {
        final size = data.getUint32(at + 12, Endian.little);
        final end = at + 32 + size;
        if (size >= 32 && end <= bytes.length && tag(end - 32, 'APETAGEX')) {
          at = end;
        } else if (size == 32) {
          at += 32;
        } else {
          return false;
        }
      } else {
        return false;
      }
    }
    return at == bytes.length;
  }

  List<AudioFrame>? mp3() {
    const rates = [44100, 48000, 32000];
    const layer1 = [
      0,
      32,
      64,
      96,
      128,
      160,
      192,
      224,
      256,
      288,
      320,
      352,
      384,
      416,
      448,
    ];
    const layer2 = [
      0,
      32,
      48,
      56,
      64,
      80,
      96,
      112,
      128,
      160,
      192,
      224,
      256,
      320,
      384,
    ];
    const layer3 = [
      0,
      32,
      40,
      48,
      56,
      64,
      80,
      96,
      112,
      128,
      160,
      192,
      224,
      256,
      320,
    ];
    const low = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160];
    const low1 = [
      0,
      32,
      48,
      56,
      64,
      80,
      96,
      112,
      128,
      144,
      160,
      176,
      192,
      224,
      256,
    ];
    final frames = <AudioFrame>[];
    var at = afterId3;
    while (at + 4 <= bytes.length) {
      if (tag(at, 'TAG') || tag(at, 'APETAGEX') || tag(at, 'ID3')) break;
      final header = u32(at);
      if (header & 0xffe00000 != 0xffe00000) return null;
      final version = header >> 19 & 3;
      final layer = header >> 17 & 3;
      final bitIndex = header >> 12 & 15;
      final rateIndex = header >> 10 & 3;
      if (version == 1 ||
          layer == 0 ||
          bitIndex == 0 ||
          bitIndex == 15 ||
          rateIndex == 3) {
        return null;
      }
      final rate =
          rates[rateIndex] ~/
          (version == 3
              ? 1
              : version == 2
              ? 2
              : 4);
      final table = version == 3
          ? (layer == 3
                ? layer1
                : layer == 2
                ? layer2
                : layer3)
          : layer == 3
          ? low1
          : low;
      final bitrate = table[bitIndex] * 1000;
      final padding = header >> 9 & 1;
      final size = layer == 3
          ? (12 * bitrate ~/ rate + padding) * 4
          : (layer == 1 && version != 3 ? 72 : 144) * bitrate ~/ rate + padding;
      if (size < 4 || size > bytes.length - at) return null;
      final seconds =
          (layer == 3
              ? 384
              : layer == 1 && version != 3
              ? 576
              : 1152) /
          rate;
      if (frames.length >= AudioFrames._maxFrames) return null;
      frames.add(AudioFrame(at, at + size, seconds));
      at += size;
    }
    return frames.isNotEmpty && _trailingMetadata(at) ? frames : null;
  }

  List<AudioFrame>? aac() {
    const rates = [
      96000,
      88200,
      64000,
      48000,
      44100,
      32000,
      24000,
      22050,
      16000,
      12000,
      11025,
      8000,
      7350,
    ];
    var at = afterId3;
    final frames = <AudioFrame>[];
    while (at + 7 <= bytes.length) {
      if (bytes[at] != 255 || bytes[at + 1] & 0xf6 != 0xf0) return null;
      final rateIndex = bytes[at + 2] >> 2 & 15;
      if (rateIndex >= rates.length) return null;
      final size =
          (bytes[at + 3] & 3) << 11 | bytes[at + 4] << 3 | bytes[at + 5] >> 5;
      final headerSize = bytes[at + 1] & 1 == 0 ? 9 : 7;
      if (size < headerSize || size > bytes.length - at) return null;
      final seconds = 1024 * (1 + (bytes[at + 6] & 3)) / rates[rateIndex];
      if (frames.length >= AudioFrames._maxFrames) return null;
      frames.add(AudioFrame(at, at + size, seconds));
      at += size;
    }
    return at == bytes.length && frames.isNotEmpty ? frames : null;
  }

  List<AudioFrame>? amr() {
    final wide = tag(0, '#!AMR-WB\n');
    if (!wide && !tag(0, '#!AMR\n')) return null;
    const narrowSizes = [
      13,
      14,
      16,
      18,
      20,
      21,
      27,
      32,
      6,
      0,
      0,
      0,
      0,
      0,
      0,
      1,
    ];
    const wideSizes = [18, 24, 33, 37, 41, 47, 51, 59, 61, 6, 0, 0, 0, 0, 0, 1];
    final sizes = wide ? wideSizes : narrowSizes;
    var at = wide ? 9 : 6;
    final frames = <AudioFrame>[];
    while (at < bytes.length) {
      final size = sizes[bytes[at] >> 3 & 15];
      if (size == 0 || size > bytes.length - at) return null;
      if (frames.length >= AudioFrames._maxFrames) return null;
      frames.add(AudioFrame(at, at + size, 0.02));
      at += size;
    }
    return frames.isNotEmpty ? frames : null;
  }
}
