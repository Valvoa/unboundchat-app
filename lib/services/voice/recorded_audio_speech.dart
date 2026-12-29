// SPDX-License-Identifier: MIT
import 'dart:typed_data';

/// Checks the actual PCM samples, including when native amplitude is absent.
///
/// This is an energy gate, not a language or speech recognizer. Require 300 ms
/// of audio and 120 ms of sustained sound above -45 dBFS. Twenty-ms windows
/// reject isolated clicks; removing DC avoids treating a biased mic as speech.
/// The app records PCM16 WAV. Malformed or unsupported WAV is not safe to send.
bool recordedWavHasSpeech(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  bool tag(int offset, String value) {
    if (offset + value.length > bytes.length) return false;
    for (var i = 0; i < value.length; i++) {
      if (bytes[offset + i] != value.codeUnitAt(i)) return false;
    }
    return true;
  }

  if (bytes.length < 12 || !tag(0, 'RIFF') || !tag(8, 'WAVE')) {
    return false;
  }
  final end = data.getUint32(4, Endian.little) + 8;
  if (end > bytes.length || end < 12) return false;
  var channels = 0;
  var sampleRate = 0;
  var pcm16 = false;
  var audioStart = 0;
  var audioLength = 0;
  for (var offset = 12; offset + 8 <= end;) {
    final size = data.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    if (start + size > end) return false;
    if (tag(offset, 'fmt ')) {
      if (size < 16) return false;
      pcm16 =
          data.getUint16(start, Endian.little) == 1 &&
          data.getUint16(start + 14, Endian.little) == 16;
      channels = data.getUint16(start + 2, Endian.little);
      sampleRate = data.getUint32(start + 4, Endian.little);
      if (data.getUint16(start + 12, Endian.little) != channels * 2) {
        return false;
      }
    } else if (tag(offset, 'data')) {
      audioStart = start;
      audioLength = size;
    }
    offset = start + size + (size.isOdd ? 1 : 0);
  }
  if (!pcm16 ||
      channels < 1 ||
      channels > 2 ||
      sampleRate < 8000 ||
      sampleRate > 192000 ||
      audioLength % (channels * 2) != 0) {
    return false;
  }
  final frames = audioLength ~/ (channels * 2);
  if (frames * 1000 < sampleRate * 300) return false;
  final windowFrames = sampleRate ~/ 50;
  var voicedFrames = 0;
  // Squared PCM16 RMS at -45 dBFS.
  const minimumMeanSquare = 33955.0;
  for (var frame = 0; frame + windowFrames <= frames; frame += windowFrames) {
    var hasEnergy = false;
    for (var channel = 0; channel < channels; channel++) {
      var sum = 0;
      var squares = 0;
      for (var i = 0; i < windowFrames; i++) {
        final offset = audioStart + ((frame + i) * channels + channel) * 2;
        final sample = data.getInt16(offset, Endian.little);
        sum += sample;
        squares += sample * sample;
      }
      final mean = sum / windowFrames;
      if (squares / windowFrames - mean * mean >= minimumMeanSquare) {
        hasEnergy = true;
      }
    }
    voicedFrames = hasEnergy ? voicedFrames + windowFrames : 0;
    if (voicedFrames * 1000 >= sampleRate * 120) return true;
  }
  return false;
}

/// Older compressed attachments retain their existing transcription route.
/// Newly captured voice always uses WAV and must pass the PCM energy gate.
bool recordedAudioHasSpeech(Uint8List bytes, String format) =>
    bytes.isNotEmpty && (format != 'wav' || recordedWavHasSpeech(bytes));
