// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'audio_frames.dart';

/// Bounded, offline duration inspection. It never creates a plaintext temp file.
abstract final class AudioMetadata {
  static Duration? duration(Uint8List bytes, String format) {
    final reader = _AudioMetadataReader(bytes);
    final seconds = switch (format) {
      'mp3' || 'aac' || 'amr' => AudioFrames.read(
        bytes,
        format,
      )?.fold<double>(0, (seconds, frame) => seconds + frame.seconds),
      'ogg' => reader.ogg(),
      'flac' => reader.flac(),
      'mp4' || '3gp' => reader.iso(),
      'webm' => reader.webm(),
      _ => null,
    };
    return seconds != null && seconds.isFinite && seconds > 0
        ? Duration(microseconds: (seconds * 1000000).round())
        : null;
  }
}

class _AudioMetadataReader {
  _AudioMetadataReader(this.bytes) : data = ByteData.sublistView(bytes);
  final Uint8List bytes;
  final ByteData data;
  bool tag(int at, String text) {
    if (at < 0 || at + text.length > bytes.length) return false;
    for (var i = 0; i < text.length; i++) {
      if (bytes[at + i] != text.codeUnitAt(i)) return false;
    }
    return true;
  }

  int u32(int at, [Endian endian = Endian.big]) => data.getUint32(at, endian);
  int u64(int at, [Endian endian = Endian.big]) => data.getUint64(at, endian);
  double? flac() {
    if (!tag(0, 'fLaC') || bytes.length < 42 || bytes[4] & 127 != 0) {
      return null;
    }
    final rate = bytes[18] << 12 | bytes[19] << 4 | bytes[20] >> 4;
    final samples = (bytes[21] & 15) * 4294967296 + u32(22);
    return rate > 0 && samples > 0 ? samples / rate : null;
  }

  double? ogg() {
    final streams = <int, ({int rate, int skip, int samples})>{};
    var at = 0;
    while (at + 27 <= bytes.length) {
      if (!tag(at, 'OggS')) return null;
      final segments = bytes[at + 26];
      final start = at + 27 + segments;
      if (start > bytes.length) return null;
      final size = bytes.sublist(at + 27, start).fold<int>(0, (a, b) => a + b);
      if (size > bytes.length - start) return null;
      final serial = u32(at + 14, Endian.little);
      if (size >= 19 && tag(start, 'OpusHead')) {
        streams[serial] = (
          rate: 48000,
          skip: data.getUint16(start + 10, Endian.little),
          samples: 0,
        );
      } else if (size >= 30 && tag(start, '\u0001vorbis')) {
        streams[serial] = (
          rate: u32(start + 12, Endian.little),
          skip: 0,
          samples: 0,
        );
      }
      final stream = streams[serial];
      final samples = u64(at + 6, Endian.little);
      if (stream != null && samples > stream.samples) {
        streams[serial] = (
          rate: stream.rate,
          skip: stream.skip,
          samples: samples,
        );
      }
      at = start + size;
    }
    if (at != bytes.length ||
        streams.isEmpty ||
        streams.values.any((s) => s.rate <= 0 || s.samples <= s.skip)) {
      return null;
    }
    return streams.values.fold<double>(
      0,
      (total, s) => total + (s.samples - s.skip) / s.rate,
    );
  }

  double? iso() {
    double? result;
    void scan(int start, int end, int depth) {
      if (depth > 6) return;
      for (var at = start; at + 8 <= end;) {
        var size = u32(at);
        var header = 8;
        if (size == 1 && at + 16 <= end) {
          size = u64(at + 8);
          header = 16;
        }
        if (size == 0) size = end - at;
        if (size < header || size > end - at) return;
        final type = String.fromCharCodes(bytes.sublist(at + 4, at + 8));
        if ({'moov', 'trak', 'mdia'}.contains(type)) {
          scan(at + header, at + size, depth + 1);
        } else if (type == 'mdhd' || type == 'mvhd') {
          if (at + header >= at + size) return;
          final wide = bytes[at + header] == 1;
          final timeAt = at + header + (wide ? 20 : 12);
          if (timeAt + (wide ? 12 : 8) > at + size) return;
          final scale = u32(timeAt);
          final ticks = wide ? u64(timeAt + 4) : u32(timeAt + 4);
          if (scale > 0 && ticks > 0) {
            final seconds = ticks / scale;
            if (result == null || seconds > result!) result = seconds;
          }
        }
        at += size;
      }
    }

    scan(0, bytes.length, 0);
    return result;
  }

  ({int value, int next, bool unknown})? _vint(
    int at,
    int end, {
    bool id = false,
  }) {
    if (at >= end || bytes[at] == 0) return null;
    var mask = 128;
    var count = 1;
    while (bytes[at] & mask == 0) {
      mask >>= 1;
      count++;
    }
    if (count > (id ? 4 : 8) || at + count > end) return null;
    var value = id ? bytes[at] : bytes[at] & (mask - 1);
    at++;
    for (var i = 1; i < count; i++) {
      value = value * 256 + bytes[at++];
    }
    return (
      value: value,
      next: at,
      unknown: !id && value == (1 << (7 * count)) - 1,
    );
  }

  Iterable<({int id, int start, int end})> _elements(int at, int end) sync* {
    while (at < end) {
      final id = _vint(at, end, id: true);
      if (id == null) return;
      final size = _vint(id.next, end);
      if (size == null) return;
      final stop = size.unknown
          ? end
          : (size.next + size.value).clamp(size.next, end);
      yield (id: id.value, start: size.next, end: stop);
      at = stop;
    }
  }

  int _uint(int start, int end) {
    var value = 0;
    for (var at = start; at < end; at++) {
      value = value * 256 + bytes[at];
    }
    return value;
  }

  double? webm() {
    var scale = 1000000;
    double? ticks;
    final opusTracks = <int>{};
    final blocks = <({int track, int ticks, int packetUs})>[];
    var incomplete = false;
    void track(int start, int end) {
      var number = 0;
      var audio = false;
      var opus = false;
      for (final field in _elements(start, end)) {
        if (field.end - field.start > 8) continue;
        if (field.id == 0xd7) number = _uint(field.start, field.end);
        if (field.id == 0x83) audio = _uint(field.start, field.end) == 2;
        if (field.id == 0x86) {
          opus = field.end - field.start == 6 && tag(field.start, 'A_OPUS');
        }
      }
      if (number > 0 && audio && opus) opusTracks.add(number);
    }

    void block(int start, int end, int cluster) {
      if (blocks.length >= 50000) {
        incomplete = true;
        return;
      }
      final number = _vint(start, end);
      if (number == null || number.next + 4 > end) {
        incomplete = true;
        return;
      }
      final at = number.next;
      // Laced packets need their own framing; never guess a duration from them.
      if (bytes[at + 2] & 6 != 0) {
        incomplete = true;
        return;
      }
      final relative = data.getInt16(at);
      final packet = at + 3;
      final toc = bytes[packet];
      final config = toc >> 3;
      final frameUs = config >= 16
          ? 2500 * (1 << (config & 3))
          : config >= 12
          ? 10000 * (1 << (config & 1))
          : const [10000, 20000, 40000, 60000][config & 3];
      var frames = toc & 3 == 0 ? 1 : 2;
      if (toc & 3 == 3) {
        if (packet + 1 >= end) {
          incomplete = true;
          return;
        }
        frames = bytes[packet + 1] & 63;
      }
      if (frames == 0 || frames * frameUs > 120000) {
        incomplete = true;
        return;
      }
      blocks.add((
        track: number.value,
        ticks: cluster + relative,
        packetUs: frames * frameUs,
      ));
    }

    void scan(int start, int end, int depth, {int cluster = 0}) {
      if (depth > 6) {
        incomplete = true;
        return;
      }
      var clusterTicks = cluster;
      for (final node in _elements(start, end)) {
        final size = node.end - node.start;
        if ({0x18538067, 0x1549a966, 0x1654ae6b, 0xa0}.contains(node.id)) {
          scan(node.start, node.end, depth + 1, cluster: clusterTicks);
        } else if (node.id == 0x1f43b675) {
          scan(node.start, node.end, depth + 1);
        } else if (node.id == 0xae) {
          track(node.start, node.end);
        } else if (node.id == 0xe7 && size <= 8) {
          clusterTicks = _uint(node.start, node.end);
        } else if (node.id == 0xa3 || node.id == 0xa1) {
          block(node.start, node.end, clusterTicks);
        } else if (node.id == 0x2ad7b1 && size <= 8) {
          scale = _uint(node.start, node.end);
        } else if (node.id == 0x4489 && (size == 4 || size == 8)) {
          ticks = size == 4
              ? data.getFloat32(node.start)
              : data.getFloat64(node.start);
        }
      }
    }

    scan(0, bytes.length, 0);
    double? seconds = ticks == null ? null : ticks! * scale / 1000000000;
    // Browser MediaRecorder often omits Duration. Unlaced Opus packets carry
    // their own frame length, so timestamps give a local conservative end time.
    if (!incomplete && opusTracks.isNotEmpty) {
      for (final item in blocks) {
        if (!opusTracks.contains(item.track)) continue;
        final end = item.ticks * scale / 1000000000 + item.packetUs / 1000000;
        if (seconds == null || end > seconds) seconds = end;
      }
    }
    return seconds;
  }
}
