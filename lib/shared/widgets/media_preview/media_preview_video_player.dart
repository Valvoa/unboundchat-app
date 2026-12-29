// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import 'media_preview_video.dart';

/// The shipped handle, backed by `video_player`.
///
/// Only ever constructed on a platform the classifier already said has an
/// implementation; everywhere else the file keeps the old hand-off and this
/// class is never reached.
final class VideoPlayerPreviewHandle implements MediaPreviewVideoHandle {
  VideoPlayerPreviewHandle(String filePath)
    : _controller = VideoPlayerController.file(File(filePath));

  final VideoPlayerController _controller;
  final _state = ValueNotifier(const MediaPreviewVideoState());

  @override
  ValueListenable<MediaPreviewVideoState> get state => _state;

  @override
  Future<void> initialize() async {
    _controller.addListener(_publish);
    try {
      await _controller.initialize();
      // log-hygiene: ignore the failed flag renders the preview's localized
      // hermesMediaUnavailable body and its hand-off affordance
    } catch (error) {
      _state.value = _state.value.copyWith(failed: true);
      return;
    }
    _publish();
  }

  void _publish() {
    final value = _controller.value;
    _state.value = _state.value.copyWith(
      ready: value.isInitialized,
      failed: value.hasError,
      playing: value.isPlaying,
      position: value.position,
      duration: value.duration,
      aspectRatio: value.aspectRatio <= 0 ? 16 / 9 : value.aspectRatio,
    );
  }

  @override
  Future<void> play() => _controller.play();

  @override
  Future<void> pause() => _controller.pause();

  @override
  Future<void> seek(Duration position) => _controller.seekTo(position);

  @override
  Widget buildSurface(BuildContext context) => AspectRatio(
    aspectRatio: _state.value.aspectRatio,
    child: VideoPlayer(_controller),
  );

  @override
  Future<void> dispose() async {
    _controller.removeListener(_publish);
    await _controller.dispose();
    _state.dispose();
  }
}
