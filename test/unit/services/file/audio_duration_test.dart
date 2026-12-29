// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

import '../../../helpers/voice_wav.dart';

List<int> _box(String type, List<int> payload) {
  final size = payload.length + 8;
  return [
    size >> 24 & 255,
    size >> 16 & 255,
    size >> 8 & 255,
    size & 255,
    ...type.codeUnits,
    ...payload,
  ];
}

Uint8List _oggPage(List<int> payload, int samples) {
  final bytes = Uint8List(28 + payload.length);
  bytes.setRange(0, 4, 'OggS'.codeUnits);
  final data = ByteData.sublistView(bytes);
  data.setUint64(6, samples, Endian.little);
  data.setUint32(14, 7, Endian.little);
  bytes[26] = 1;
  bytes[27] = payload.length;
  bytes.setRange(28, bytes.length, payload);
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('MP3 and AAC timing is read without a platform audio plug-in', () async {
    final frame = [0xff, 0xfb, 0x90, 0, ...List<int>.filled(413, 0)];
    expect(
      await FilePickerService.audioDuration(
        Uint8List.fromList([...frame, ...frame]),
        'audio/mpeg',
      ),
      const Duration(microseconds: 52245),
    );
    final aac = [0xff, 0xf1, 0x50, 0x80, 1, 0x3f, 0xfc, 0, 0];
    expect(
      await FilePickerService.audioDuration(
        Uint8List.fromList([...aac, ...aac]),
        'audio/aac',
      ),
      const Duration(microseconds: 46440),
    );
  });
  test('FLAC uses total samples and sample rate', () async {
    final bytes = Uint8List(42)..setRange(0, 4, 'fLaC'.codeUnits);
    bytes[4] = 0x80;
    bytes[7] = 34;
    ByteData.sublistView(bytes).setUint64(18, 48000 << 44 | 15 << 36 | 24000);
    expect(
      await FilePickerService.audioDuration(bytes, 'audio/flac'),
      const Duration(milliseconds: 500),
    );
  });
  test('Ogg Opus subtracts pre-skip from the final granule', () async {
    final head = Uint8List(19)..setRange(0, 8, 'OpusHead'.codeUnits);
    head[8] = 1;
    head[9] = 1;
    ByteData.sublistView(head).setUint16(10, 312, Endian.little);
    final bytes = Uint8List.fromList([
      ..._oggPage(head, 0),
      ..._oggPage([0], 24312),
    ]);
    expect(
      await FilePickerService.audioDuration(bytes, 'audio/ogg'),
      const Duration(milliseconds: 500),
    );
  });
  test('AMR counts complete twenty millisecond frames', () async {
    final frame = [4, ...List<int>.filled(12, 0)];
    expect(
      await FilePickerService.audioDuration(
        Uint8List.fromList([...'#!AMR\n'.codeUnits, ...frame, ...frame]),
        'audio/amr',
      ),
      const Duration(milliseconds: 40),
    );
  });
  test('M4A and 3GP inspect the media timescale', () async {
    final media = Uint8List(24);
    final data = ByteData.sublistView(media);
    data.setUint32(12, 48000);
    data.setUint32(16, 24000);
    final bytes = Uint8List.fromList(
      _box('moov', _box('trak', _box('mdia', _box('mdhd', media)))),
    );
    for (final mime in ['audio/mp4', 'audio/3gpp']) {
      expect(
        await FilePickerService.audioDuration(bytes, mime),
        const Duration(milliseconds: 500),
      );
    }
  });
  test('WebM applies its timecode scale to duration', () async {
    final duration = ByteData(8)..setFloat64(0, 500);
    final info = [
      0x2a,
      0xd7,
      0xb1,
      0x83,
      0x0f,
      0x42,
      0x40,
      0x44,
      0x89,
      0x88,
      ...duration.buffer.asUint8List(),
    ];
    final bytes = Uint8List.fromList([
      0x18,
      0x53,
      0x80,
      0x67,
      0xff,
      0x15,
      0x49,
      0xa9,
      0x66,
      0x80 | info.length,
      ...info,
    ]);
    expect(
      await FilePickerService.audioDuration(bytes, 'audio/webm'),
      const Duration(milliseconds: 500),
    );
  });
  test('MediaRecorder WebM without Duration uses Opus block timing', () async {
    final track = [
      0xd7,
      0x81,
      1,
      0x83,
      0x81,
      2,
      0x86,
      0x86,
      ...'A_OPUS'.codeUnits,
    ];
    final tracks = [0xae, 0x80 | track.length, ...track];
    final cluster = [0xe7, 0x82, 1, 0xe0, 0xa3, 0x85, 0x81, 0, 0, 0x80, 0x98];
    final bytes = Uint8List.fromList([
      0x18,
      0x53,
      0x80,
      0x67,
      0xff,
      0x16,
      0x54,
      0xae,
      0x6b,
      0x80 | tracks.length,
      ...tracks,
      0x1f,
      0x43,
      0xb6,
      0x75,
      0x80 | cluster.length,
      ...cluster,
    ]);
    expect(
      await FilePickerService.audioDuration(bytes, 'audio/webm'),
      const Duration(milliseconds: 500),
    );
  });
  test('WAV duration ignores a false byte-rate field', () async {
    final bytes = voiceWav();
    ByteData.sublistView(bytes).setUint32(28, 200000000, Endian.little);
    expect(
      await FilePickerService.audioDuration(bytes, 'audio/wav'),
      const Duration(milliseconds: 500),
    );
  });
  test('missing or malformed timing stays unknown', () async {
    for (final mime in ['audio/webm', 'audio/flac', 'audio/ogg', 'audio/mp4']) {
      expect(
        await FilePickerService.audioDuration(
          Uint8List.fromList([1, 2, 3]),
          mime,
        ),
        isNull,
      );
    }
  });
}
