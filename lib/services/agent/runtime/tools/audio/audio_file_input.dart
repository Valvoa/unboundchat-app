// SPDX-License-Identifier: MIT
import '../../../../file/file_picker_service.dart';

/// Shared limits for attached files and the audio tool.
abstract final class AudioFileInput {
  static const maxBytes = FilePickerService.maxDocumentSize;
  static const maxDuration = FilePickerService.maxAttachedAudioDuration;

  /// Audio-only containers require an audio MIME, not just a video suffix.
  static String? format(String path, String? mimeType) {
    return FilePickerService.audioFormat(path, mimeType);
  }
}
