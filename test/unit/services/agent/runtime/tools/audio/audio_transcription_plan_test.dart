// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_transcription_plan.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';

import '../../../../../../helpers/long_audio.dart';
import '../../../../../../helpers/silent_error_log_capture.dart';
import '../../../../../../helpers/voice_wav.dart';

void main() {
  test('T8 U8 a tiny MP3 tail is rebalanced without losing a frame', () async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final bytes = Uint8List.sublistView(
      fiveMinuteMp3(id3: false),
      0,
      5001 * 384,
    );
    final plan = AudioTranscriptionPlan.create(
      bytes,
      'mp3',
      const Duration(milliseconds: 120024),
    );
    expect(plan.pieces, hasLength(3));
    expect(plan.pieces.last.length, greaterThanOrEqualTo(30 * 16000));
    expect(plan.pieces.expand((piece) => piece).toList(), bytes);
    for (final piece in plan.pieces) {
      final duration = await FilePickerService.audioDuration(
        piece,
        'audio/mp3',
      );
      expect(duration!.inMilliseconds, inInclusiveRange(30000, 60000));
    }
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=chat.audio_plan.degraded'),
          contains('phase=short_tail_rebalanced'),
          contains('errorCode=attachment_metadata_invalid'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
    expect(
      logs.lines.where(
        (line) => line.contains('event=chat.audio_piece.observed'),
      ),
      hasLength(3),
    );
  });

  for (final format in ['wav', 'mp3']) {
    test('five-minute $format has five complete one-minute files', () async {
      final original = format == 'wav'
          ? voiceWav(milliseconds: 300000)
          : fiveMinuteMp3();
      final plan = AudioTranscriptionPlan.create(
        original,
        format,
        const Duration(minutes: 5),
      );
      expect(plan.pieces, hasLength(5));
      var total = Duration.zero;
      for (final piece in plan.pieces) {
        final duration = await FilePickerService.audioDuration(
          piece,
          'audio/$format',
        );
        expect(duration, isNotNull);
        expect(duration!.inMilliseconds, inInclusiveRange(59999, 60000));
        total += duration;
        if (format == 'wav') {
          final data = ByteData.sublistView(piece);
          expect(String.fromCharCodes(piece.sublist(0, 4)), 'RIFF');
          expect(data.getUint32(4, Endian.little), piece.length - 8);
          expect(data.getUint32(40, Endian.little), piece.length - 44);
          expect(data.getUint16(32, Endian.little), 2);
          expect(piece.sublist(44), original.sublist(44, piece.length));
        } else {
          // Header parsing independent of the splitter/metadata frame parser.
          expect(piece.length, 960000);
          for (var at = 0; at < piece.length; at += 384) {
            expect(piece.sublist(at, at + 4), [0xff, 0xfb, 0x94, 0xc0]);
          }
        }
      }
      expect(
        (total - const Duration(minutes: 5)).inMicroseconds.abs(),
        lessThanOrEqualTo(24000),
      );
      expect(plan.maxTokens, 4096);
    });
  }
  test('an unsliced MP3 keeps its valid seek metadata', () {
    final original = Uint8List.sublistView(
      fiveMinuteMp3(id3: false, seekIndex: true),
      0,
      960000,
    );
    final header = ByteData.sublistView(original);
    header.setUint32(29, 2500);
    header.setUint32(33, 960000);
    final plan = AudioTranscriptionPlan.create(
      original,
      'mp3',
      const Duration(seconds: 60),
    );
    expect(plan.pieces.single.sublist(21, 37), original.sublist(21, 37));
  });
  test('a sliced MP3 cannot advertise the original whole-file length', () {
    final original = fiveMinuteMp3(id3: false, seekIndex: true);
    final plan = AudioTranscriptionPlan.create(
      original,
      'mp3',
      const Duration(minutes: 5),
    );
    expect(plan.pieces.first.sublist(21, 25), [0, 0, 0, 0]);
    expect(String.fromCharCodes(original.sublist(21, 25)), 'Info');
  });
  test('exactly ten minutes of MP3 is not rounded above the limit', () async {
    final five = fiveMinuteMp3(id3: false);
    final bytes = Uint8List(five.length * 2)
      ..setAll(0, five)
      ..setAll(five.length, five);
    final duration = await FilePickerService.audioDuration(bytes, 'audio/mp3');
    expect(duration, const Duration(minutes: 10));
    final plan = AudioTranscriptionPlan.create(bytes, 'mp3', duration!);
    expect(plan.pieces, hasLength(10));
  });
  test('AAC and both AMR rates split with independent headers', () async {
    for (final format in ['aac', 'amr', 'amr-wide']) {
      final wide = format == 'amr-wide';
      final frame = format == 'aac'
          ? [0xff, 0xf1, 0x4c, 0x80, 1, 0x3f, 0xfc, 0, 0]
          : [4, ...List<int>.filled(wide ? 17 : 12, 0)];
      final count = format == 'aac' ? 5625 : 6000;
      final prefix = format == 'aac'
          ? <int>[]
          : (wide ? '#!AMR-WB\n' : '#!AMR\n').codeUnits;
      final bytes = Uint8List(prefix.length + count * frame.length)
        ..setAll(0, prefix);
      for (var at = prefix.length; at < bytes.length; at += frame.length) {
        bytes.setAll(at, frame);
      }
      final kind = format == 'aac' ? 'aac' : 'amr';
      final plan = AudioTranscriptionPlan.create(
        bytes,
        kind,
        const Duration(minutes: 2),
      );
      var total = Duration.zero;
      for (final piece in plan.pieces) {
        if (kind == 'amr') expect(piece.sublist(0, prefix.length), prefix);
        final duration = (await FilePickerService.audioDuration(
          piece,
          'audio/$kind',
        ))!;
        expect(duration.inMicroseconds, lessThanOrEqualTo(60000001));
        total += duration;
      }
      expect(
        (total - const Duration(minutes: 2)).inMicroseconds.abs(),
        lessThan(3),
      );
    }
  });
  test('container token allowance scales and caps without changing bytes', () {
    for (final entry in {90: 4096, 121: 8192, 300: 12288, 600: 16384}.entries) {
      final bytes = timedM4a(entry.key);
      final plan = AudioTranscriptionPlan.create(
        bytes,
        'mp4',
        Duration(seconds: entry.key),
      );
      expect(plan.pieces.single, same(bytes));
      expect(plan.maxTokens, entry.value);
    }
  });
  test('float WAV pieces carry their own sample-count fact chunk', () async {
    final bytes = Uint8List(46 + 16000 * 65 * 4)..setRange(0, 36, voiceWav());
    final header = ByteData.sublistView(bytes);
    header.setUint32(4, bytes.length - 8, Endian.little);
    header.setUint32(16, 18, Endian.little);
    header.setUint16(20, 3, Endian.little);
    header.setUint32(28, 64000, Endian.little);
    header.setUint16(32, 4, Endian.little);
    header.setUint16(34, 32, Endian.little);
    bytes.setAll(38, 'data'.codeUnits);
    header.setUint32(42, bytes.length - 46, Endian.little);
    final plan = AudioTranscriptionPlan.create(
      bytes,
      'wav',
      const Duration(seconds: 65),
    );
    expect(plan.pieces, hasLength(2));
    for (final entry in plan.pieces.indexed) {
      final piece = entry.$2;
      final data = ByteData.sublistView(piece);
      expect(String.fromCharCodes(piece.sublist(38, 42)), 'fact');
      expect(data.getUint32(42, Endian.little), 4);
      expect(data.getUint32(46, Endian.little), entry.$1 == 0 ? 960000 : 80000);
      expect(String.fromCharCodes(piece.sublist(50, 54)), 'data');
      expect(data.getUint32(54, Endian.little), piece.length - 58);
      expect(
        await FilePickerService.audioDuration(piece, 'audio/wav'),
        Duration(seconds: entry.$1 == 0 ? 60 : 5),
      );
    }
  });
  test('WAV chunk metadata has a fixed bound too', () {
    final bytes = Uint8List(46 + 100000 * 8)..setRange(0, 46, voiceWav());
    final data = ByteData.sublistView(bytes);
    data.setUint32(4, bytes.length - 8, Endian.little);
    data.setUint32(40, 2, Endian.little);
    for (var at = 46; at < bytes.length; at += 8) {
      bytes.setAll(at, 'data'.codeUnits);
    }
    expect(
      () => AudioTranscriptionPlan.create(
        bytes,
        'wav',
        const Duration(microseconds: 63),
      ),
      throwsFormatException,
    );
  });
  test('an MP3 metadata tag cannot hide later audio', () async {
    final frame = Uint8List.sublistView(fiveMinuteMp3(id3: false), 0, 384);
    final bytes = Uint8List.fromList([
      ...frame,
      73,
      68,
      51,
      4,
      0,
      0,
      0,
      0,
      0,
      0,
      ...frame,
    ]);
    expect(await FilePickerService.audioDuration(bytes, 'audio/mp3'), isNull);
    expect(
      () => AudioTranscriptionPlan.create(
        bytes,
        'mp3',
        const Duration(milliseconds: 48),
      ),
      throwsFormatException,
    );
  });
  test(
    'complete trailing MP3 metadata is omitted without dropping frames',
    () async {
      final audio = Uint8List.sublistView(fiveMinuteMp3(id3: false), 0, 768);
      final tag = Uint8List(128)..setAll(0, 'TAG'.codeUnits);
      final id3 = [73, 68, 51, 4, 0, 0, 0, 0, 0, 0];
      final ape = Uint8List(64)
        ..setAll(0, 'APETAGEX'.codeUnits)
        ..setAll(32, 'APETAGEX'.codeUnits);
      ByteData.sublistView(ape).setUint32(12, 32, Endian.little);
      for (final tail in [tag, id3, ape]) {
        final bytes = Uint8List.fromList([...audio, ...tail]);
        expect(
          await FilePickerService.audioDuration(bytes, 'audio/mp3'),
          const Duration(milliseconds: 48),
        );
        expect(
          AudioTranscriptionPlan.create(
            bytes,
            'mp3',
            const Duration(milliseconds: 48),
          ).pieces.single,
          audio,
        );
      }
    },
  );
  test('truncated frames and malformed WAV cannot become partial files', () {
    for (final format in ['wav', 'mp3', 'aac', 'amr']) {
      expect(
        () => AudioTranscriptionPlan.create(
          Uint8List(12),
          format,
          const Duration(seconds: 1),
        ),
        throwsFormatException,
      );
    }
    final mp3 = fiveMinuteMp3();
    expect(
      () => AudioTranscriptionPlan.create(
        Uint8List.sublistView(mp3, 0, mp3.length - 1),
        'mp3',
        const Duration(minutes: 5),
      ),
      throwsFormatException,
    );
  });
  test(
    'attachments have ten minutes while the recorder stays at sixty seconds',
    () {
      expect(FilePickerService.maxAttachedAudioDuration.inSeconds, 600);
      expect(FilePickerService.maxAudioDuration.inSeconds, 60);
      expect(AudioRecorderService.maxDuration.inSeconds, 60);
    },
  );
}
