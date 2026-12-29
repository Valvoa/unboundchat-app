// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/services/audio/audio_cue_service.dart';

const _script = 'scripts/generate_audio_cues.py';
const _directory = 'assets/audio';

/// Stated length in milliseconds and peak in dBFS of every cue.
const _stated = {
  'send': (60, -6),
  'receive': (500, -12),
  'toggle': (40, -12),
  'success': (360, -12),
  'error': (220, -6),
};

Future<ProcessResult> _check(String root) => Process.run(
  Platform.isWindows ? 'python' : 'python3',
  ['-B', p.join(root, _script), '--check'],
);

void main() {
  test('the tracked cues are the output of the script', () async {
    final result = await _check(Directory.current.path);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });

  test('every cue has a file and every file has a cue', () {
    final files = Directory(
      _directory,
    ).listSync().map((file) => '$_directory/${p.basename(file.path)}');
    expect(files, unorderedEquals(AudioCue.values.map((cue) => cue.assetPath)));
    expect(_stated.keys, unorderedEquals(AudioCue.values.map((c) => c.name)));
  });

  for (final cue in AudioCue.values) {
    test('${cue.name} is a WAV of the stated length and peak', () {
      final bytes = File(cue.assetPath).readAsBytesSync();
      final data = ByteData.sublistView(bytes);
      String tag(int offset) => String.fromCharCodes(bytes, offset, offset + 4);
      expect(tag(0), 'RIFF');
      expect(data.getUint32(4, Endian.little), bytes.length - 8);
      expect(tag(8), 'WAVE');
      expect(tag(12), 'fmt ');
      expect(data.getUint32(16, Endian.little), 16);
      expect(data.getUint16(20, Endian.little), 1, reason: 'PCM');
      expect(data.getUint16(22, Endian.little), 1, reason: 'mono');
      expect(data.getUint32(24, Endian.little), 44100);
      expect(data.getUint16(34, Endian.little), 16, reason: 'bits per sample');
      expect(tag(36), 'data');
      expect(data.getUint32(40, Endian.little), bytes.length - 44);

      final samples = [
        for (var offset = 44; offset < bytes.length; offset += 2)
          data.getInt16(offset, Endian.little),
      ];
      final (milliseconds, peak) = _stated[cue.name]!;
      expect(samples.length / 44.1, closeTo(milliseconds, 10));
      final highest = samples.map((sample) => sample.abs()).reduce(math.max);
      expect(20 * math.log(highest / 32768) / math.ln10, closeTo(peak, 1));
      expect(samples.last, 0);
      expect(
        samples.indexWhere((sample) => sample != 0),
        lessThan(10),
        reason: 'no silence before the tone',
      );
    });
  }

  test('a changed byte makes the check fail and is not repaired', () async {
    final root = Directory.systemTemp.createTempSync('audio_cues_');
    addTearDown(() => root.deleteSync(recursive: true));
    for (final path in [_script, ...AudioCue.values.map((c) => c.assetPath)]) {
      final copy = File(p.join(root.path, path));
      copy.parent.createSync(recursive: true);
      File(path).copySync(copy.path);
    }
    final untouched = await _check(root.path);
    expect(untouched.exitCode, 0, reason: '${untouched.stderr}');

    final cue = File(p.join(root.path, AudioCue.receive.assetPath));
    final changed = cue.readAsBytesSync();
    changed[changed.length ~/ 2] ^= 1;
    cue.writeAsBytesSync(changed);

    final result = await _check(root.path);
    expect(result.exitCode, 1);
    expect(result.stderr, contains(p.basename(cue.path)));
    expect(cue.readAsBytesSync(), changed);
  });
}
