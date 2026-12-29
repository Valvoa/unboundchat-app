// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Where one video preview has got to.
@immutable
final class MediaPreviewVideoState {
  const MediaPreviewVideoState({
    this.ready = false,
    this.failed = false,
    this.playing = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.aspectRatio = 16 / 9,
  });

  final bool ready;
  final bool failed;
  final bool playing;
  final Duration position;
  final Duration duration;
  final double aspectRatio;

  MediaPreviewVideoState copyWith({
    bool? ready,
    bool? failed,
    bool? playing,
    Duration? position,
    Duration? duration,
    double? aspectRatio,
  }) => MediaPreviewVideoState(
    ready: ready ?? this.ready,
    failed: failed ?? this.failed,
    playing: playing ?? this.playing,
    position: position ?? this.position,
    duration: duration ?? this.duration,
    aspectRatio: aspectRatio ?? this.aspectRatio,
  );
}

/// One playable video source and the surface that shows it.
///
/// The preview owns nothing native: it drives this handle, and the handle is
/// the only thing that knows about a plugin. That is what lets a widget test
/// exercise the chrome — the real player has no Windows or Linux
/// implementation, and Flutter tests run on Linux.
abstract interface class MediaPreviewVideoHandle {
  ValueListenable<MediaPreviewVideoState> get state;

  /// Opens the source. Failure is reported through [state], never thrown.
  Future<void> initialize();
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);

  /// The video surface itself, already sized by its aspect ratio.
  Widget buildSurface(BuildContext context);

  Future<void> dispose();
}

/// Builds a handle for one already-leased plaintext file path.
typedef MediaPreviewVideoHandleFactory =
    MediaPreviewVideoHandle Function(String filePath);

/// `m:ss`, or `h:mm:ss` past an hour. Digits only, so no string is needed.
String formatMediaPreviewDuration(Duration duration) {
  final total = duration.isNegative ? Duration.zero : duration;
  final hours = total.inHours;
  final minutes = total.inMinutes % 60;
  final seconds = total.inSeconds % 60;
  final paddedSeconds = seconds.toString().padLeft(2, '0');
  if (hours == 0) return '$minutes:$paddedSeconds';
  return '$hours:${minutes.toString().padLeft(2, '0')}:$paddedSeconds';
}
