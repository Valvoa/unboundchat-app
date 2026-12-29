// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import '../../../../../core/errors/exceptions.dart';
import '../../../../logging/app_logger.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/log_fields.dart';

import 'audio_file_input.dart';
import 'audio_frames.dart';

/// An in-memory request plan. Container formats stay intact; raw audio is cut
/// only at sample/frame boundaries. No decoded audio or temp files are made.
class AudioTranscriptionPlan {
  AudioTranscriptionPlan._(this.pieces, this.maxTokens);
  final List<Uint8List> pieces;
  final int maxTokens;

  static const pieceDuration = Duration(seconds: 60);

  static AudioTranscriptionPlan create(
    Uint8List bytes,
    String format,
    Duration duration,
  ) {
    if (bytes.length > AudioFileInput.maxBytes ||
        duration <= Duration.zero ||
        duration > AudioFileInput.maxDuration) {
      throw const FormatException('Audio exceeds transcription limits');
    }
    final pieces = switch (format) {
      'wav' => _wav(bytes),
      'mp3' || 'aac' || 'amr' => _framed(bytes, format),
      _ => [bytes],
    };
    final units = (duration.inMicroseconds / 120000000).ceil();
    return AudioTranscriptionPlan._(
      pieces,
      pieces.length > 1 ? 4096 : (units * 4096).clamp(4096, 16384),
    );
  }

  static List<Uint8List> _framed(Uint8List bytes, String format) {
    final frames = AudioFrames.read(bytes, format);
    if (frames == null) throw const FormatException('Invalid audio frames');
    final prefix = format == 'amr'
        ? Uint8List.sublistView(bytes, 0, frames.first.start)
        : Uint8List(0);
    final groups = <({int start, int end, double seconds})>[];
    var first = 0;
    var seconds = 0.0;
    for (var index = 0; index < frames.length; index++) {
      final frame = frames[index];
      // Allow floating-point rounding only, never another encoded frame.
      if (seconds + frame.seconds > pieceDuration.inSeconds + 1e-9 &&
          index > first) {
        groups.add((start: first, end: index, seconds: seconds));
        first = index;
        seconds = 0;
      }
      seconds += frame.seconds;
    }
    groups.add((start: first, end: frames.length, seconds: seconds));
    // A sub-ten-second tail often contains only encoder padding or silence.
    // Give it speech context from its predecessor, preserving every frame and
    // the sixty-second request bound rather than asking the model to guess.
    if (groups.length > 1 && groups.last.seconds < 10) {
      final tail = groups.removeLast();
      final previous = groups.removeLast();
      final total = previous.seconds + tail.seconds;
      var split = previous.start;
      var leftSeconds = 0.0;
      while (split < tail.end - 1 &&
          leftSeconds + frames[split].seconds <= total / 2) {
        leftSeconds += frames[split++].seconds;
      }
      groups.add((start: previous.start, end: split, seconds: leftSeconds));
      groups.add((start: split, end: tail.end, seconds: total - leftSeconds));
      AppLogger.instance.event(
        LogEvents.chatAudioPlanDegraded,
        fields: {
          'phase': LogValue.token('short_tail_rebalanced'),
          'tailDurationMs': LogValue.count((tail.seconds * 1000).round()),
          'pieceCount': LogValue.count(groups.length),
          'errorCode': LogValue.errorCode(
            AppErrorCode.attachmentMetadataInvalid,
          ),
          'errorRuntimeType': LogValue.errorType(
            StateError('short_audio_tail'),
          ),
        },
      );
    }
    final pieces = <Uint8List>[];
    for (final (index, group) in groups.indexed) {
      final start = frames[group.start].start;
      final end = frames[group.end - 1].end;
      final piece = Uint8List(prefix.length + end - start);
      piece.setAll(0, prefix);
      piece.setRange(prefix.length, piece.length, bytes, start);
      if (format == 'mp3' && group.start == 0 && group.end < frames.length) {
        _clearMp3Index(piece, frames.first.end - frames.first.start);
      }
      pieces.add(piece);
      AppLogger.instance.event(
        LogEvents.chatAudioPieceObserved,
        fields: {
          'phase': LogValue.token('planned'),
          'pieceIndex': LogValue.count(index),
          'pieceCount': LogValue.count(groups.length),
          'durationMs': LogValue.count((group.seconds * 1000).round()),
          'byteCount': LogValue.count(piece.length),
          'frameCount': LogValue.count(group.end - group.start),
        },
      );
    }
    return pieces;
  }

  static void _clearMp3Index(Uint8List piece, int firstFrameSize) {
    if (piece[1] >> 1 & 3 != 1) return;
    final version = piece[1] >> 3 & 3;
    final mono = piece[3] >> 6 == 3;
    final sideInfo = version == 3 ? (mono ? 17 : 32) : (mono ? 9 : 17);
    final crc = piece[1] & 1 == 0 ? 2 : 0;
    // Optional Xing/Info and VBRI indexes describe the original full file.
    // Leaving them on a slice makes decoders trust a stale duration/seek map.
    // Their ancillary bytes are not speech; raw MP3 needs neither index.
    for (final at in [4 + crc + sideInfo, 36]) {
      if (at + 4 > firstFrameSize) continue;
      final tag = String.fromCharCodes(piece.sublist(at, at + 4));
      if (tag == 'Xing' || tag == 'Info' || tag == 'VBRI') {
        piece.fillRange(at, at + 4, 0);
      }
    }
  }

  static List<Uint8List> _wav(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    bool tag(int at, String text) {
      if (at + text.length > bytes.length) return false;
      for (var i = 0; i < text.length; i++) {
        if (bytes[at + i] != text.codeUnitAt(i)) return false;
      }
      return true;
    }

    Never invalid() => throw const FormatException('Invalid PCM WAV');
    if (bytes.length < 12 || !tag(0, 'RIFF') || !tag(8, 'WAVE')) invalid();
    final end = data.getUint32(4, Endian.little) + 8;
    if (end > bytes.length || end < 12) invalid();
    Uint8List? fmt;
    final ranges = <({int start, int size})>[];
    var at = 12;
    var chunks = 0;
    while (at + 8 <= end) {
      // Bound metadata scans as well as the total encoded byte count.
      if (chunks++ >= 100000) invalid();
      final size = data.getUint32(at + 4, Endian.little);
      final start = at + 8;
      if (size > end - start) invalid();
      if (tag(at, 'fmt ')) {
        if (fmt != null || size < 16 || size > 64) invalid();
        fmt = Uint8List.sublistView(bytes, start, start + size);
      } else if (tag(at, 'data')) {
        ranges.add((start: start, size: size));
      }
      at = start + size + (size.isOdd ? 1 : 0);
    }
    if (at != end || fmt == null || ranges.isEmpty) invalid();
    final layout = ByteData.sublistView(fmt);
    final encoding = layout.getUint16(0, Endian.little);
    final channels = layout.getUint16(2, Endian.little);
    final rate = layout.getUint32(4, Endian.little);
    final align = layout.getUint16(12, Endian.little);
    final bits = layout.getUint16(14, Endian.little);
    if ((encoding != 1 && encoding != 3) ||
        channels == 0 ||
        rate == 0 ||
        bits == 0 ||
        bits % 8 != 0 ||
        align != channels * bits ~/ 8 ||
        ranges.any((range) => range.size % align != 0)) {
      invalid();
    }
    final payloadSize = ranges.fold<int>(0, (sum, range) => sum + range.size);
    if (payloadSize == 0) invalid();
    final capacity = rate * align * pieceDuration.inSeconds;
    final fmtEnd = 20 + fmt.length + (fmt.length.isOdd ? 1 : 0);
    final headerSize = fmtEnd + (encoding == 3 ? 12 : 0) + 8;
    final pieces = <Uint8List>[];
    var rangeIndex = 0;
    var rangeOffset = 0;
    for (var consumed = 0; consumed < payloadSize;) {
      final size = (payloadSize - consumed).clamp(0, capacity);
      final piece = Uint8List(headerSize + size + (size.isOdd ? 1 : 0));
      final header = ByteData.sublistView(piece);
      piece.setAll(0, 'RIFF'.codeUnits);
      header.setUint32(4, piece.length - 8, Endian.little);
      piece.setAll(8, 'WAVEfmt '.codeUnits);
      header.setUint32(16, fmt.length, Endian.little);
      piece.setAll(20, fmt);
      // Correct even a bogus source byte rate from the validated sample layout.
      header.setUint32(28, rate * align, Endian.little);
      if (encoding == 3) {
        // Float WAV needs its own decoded sample count, not the source count.
        piece.setAll(fmtEnd, 'fact'.codeUnits);
        header.setUint32(fmtEnd + 4, 4, Endian.little);
        header.setUint32(fmtEnd + 8, size ~/ align, Endian.little);
      }
      piece.setAll(headerSize - 8, 'data'.codeUnits);
      header.setUint32(headerSize - 4, size, Endian.little);
      var written = 0;
      while (written < size) {
        final range = ranges[rangeIndex];
        final count = (range.size - rangeOffset).clamp(0, size - written);
        piece.setRange(
          headerSize + written,
          headerSize + written + count,
          bytes,
          range.start + rangeOffset,
        );
        written += count;
        rangeOffset += count;
        if (rangeOffset == range.size) {
          rangeIndex++;
          rangeOffset = 0;
        }
      }
      pieces.add(piece);
      consumed += size;
    }
    return pieces;
  }
}
