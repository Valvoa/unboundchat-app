// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:audioplayers/audioplayers.dart' as linux_audio;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'audio_backend_gate.dart';

/// Plays short UI audio cues for tactile feedback.
///
/// Singleton service that pre-loads 5 short sounds:
/// send, receive, toggle, success, error.
///
/// Volume is kept at 30% for subtlety. Sounds can be
/// disabled via [enabled] toggle (persisted in SharedPreferences).
class AudioCueService {
  AudioCueService({AudioBackendGate? backendGate})
    : _backendGate = backendGate ?? AudioBackendGate();

  final AudioBackendGate _backendGate;

  static const String _prefKey = 'audio_cues_enabled';
  static const String _cacheVersionKey = 'audio_cue_cache_version';
  static const double _defaultVolume = 0.3;

  bool _initialized = false;
  bool _enabled = false;

  final Map<AudioCue, _AudioCuePlayer> _players = {};

  bool get enabled => _enabled;

  /// Initialize the service: load preference and pre-create players.
  Future<void> initialize() async {
    if (_initialized) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_prefKey) ?? true;

      if (Platform.isWindows) {
        // just_audio_windows has produced native SMTC crashes in release
        // builds. Audio cues are optional, so skip the plugin on Windows.
        _enabled = false;
        _initialized = true;
        AppLogger.instance.event(
          LogEvents.uiAudioCueInitializationObserved,
          fields: {
            'enabled': LogValue.flag(false),
            'reason': LogValue.token('windows_disabled'),
          },
        );
        return;
      }

      // A Linux player that cannot build playbin aborts the app natively, so
      // build none. Cues stay off for this session only; the saved preference
      // is untouched and the gate owns the diagnostic.
      if (!await _backendGate.isAvailable()) {
        _enabled = false;
        _initialized = true;
        AppLogger.instance.event(
          LogEvents.uiAudioCueInitializationObserved,
          fields: {
            'enabled': LogValue.flag(false),
            'reason': LogValue.token('audio_backend_unavailable'),
          },
        );
        return;
      }

      // Clear just_audio asset cache on version change
      await _clearCacheIfVersionChanged(prefs);

      // Pre-create players for each cue
      for (final cue in AudioCue.values) {
        final player = _AudioCuePlayer();
        await player.setVolume(_defaultVolume);
        try {
          await player.setAsset(cue.assetPath);
        } catch (e) {
          AppLogger.instance.event(
            LogEvents.uiAudioCueTrace,
            fields: {
              'phase': LogValue.token('asset_load'),
              'cue': LogValue.name(cue),
            },
            error: e,
          );
        }
        _players[cue] = player;
      }

      _initialized = true;
      AppLogger.instance.event(
        LogEvents.uiAudioCueInitializationObserved,
        fields: {'enabled': LogValue.flag(_enabled)},
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiAudioCueInitializationFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Toggle audio cues on/off and persist.
  Future<void> setEnabled(bool value) async {
    _enabled = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefKey, value);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiAudioCueSettingFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Play a specific audio cue if enabled.
  Future<void> play(AudioCue cue) async {
    if (!_enabled || !_initialized) return;

    final player = _players[cue];
    if (player == null) return;

    try {
      await player.seek(Duration.zero);
      await player.play();
    } catch (e) {
      // Silently ignore playback errors — audio cues are non-critical
      AppLogger.instance.event(
        LogEvents.uiAudioCueTrace,
        fields: {
          'phase': LogValue.token('playback'),
          'cue': LogValue.name(cue),
        },
        error: e,
      );
    }
  }

  // Convenience methods
  Future<void> playSend() => play(AudioCue.send);
  Future<void> playReceive() => play(AudioCue.receive);
  Future<void> playToggle() => play(AudioCue.toggle);
  Future<void> playSuccess() => play(AudioCue.success);
  Future<void> playError() => play(AudioCue.error);

  /// Clear the just_audio asset cache when the app version
  /// changes, so updated audio files are picked up.
  Future<void> _clearCacheIfVersionChanged(SharedPreferences prefs) async {
    try {
      final info = await PackageInfo.fromPlatform();
      final currentVersion = info.version;
      final cachedVersion = prefs.getString(_cacheVersionKey);

      if (cachedVersion != currentVersion) {
        final tempDir = await getTemporaryDirectory();
        final cacheDir = Directory('${tempDir.path}/just_audio_cache');
        if (cacheDir.existsSync()) {
          cacheDir.deleteSync(recursive: true);
          AppLogger.instance.event(
            LogEvents.uiAudioCueCacheOk,
            fields: {
              'previousVersion': LogValue.token(cachedVersion ?? 'none'),
              'currentVersion': LogValue.token(currentVersion),
            },
          );
        }
        await prefs.setString(_cacheVersionKey, currentVersion);
      }
    } catch (e) {
      AppLogger.instance.event(LogEvents.uiAudioCueCacheTrace, error: e);
    }
  }

  /// Dispose all players (call on app shutdown).
  Future<void> dispose() async {
    for (final player in _players.values) {
      await player.dispose();
    }
    _players.clear();
    _initialized = false;
  }
}

// Linux uses the same installed GStreamer player as voice messages. Construct
// only that backend: constructing just_audio also invokes its absent Linux
// platform channel, even before an asset is loaded.
class _AudioCuePlayer {
  final AudioPlayer? _standard = Platform.isLinux ? null : AudioPlayer();
  final linux_audio.AudioPlayer? _linux = Platform.isLinux
      ? linux_audio.AudioPlayer()
      : null;

  Future<void> setVolume(double volume) async {
    if (_linux case final player?) {
      await player.setVolume(volume);
    } else {
      await _standard!.setVolume(volume);
    }
  }

  Future<void> setAsset(String path) async {
    if (_linux case final player?) {
      // Keep the preloaded source available after each completed cue.
      await player.setReleaseMode(linux_audio.ReleaseMode.stop);
      // AssetSource is relative to Flutter's assets/ directory.
      await player.setSource(linux_audio.AssetSource(path.substring(7)));
    } else {
      await _standard!.setAsset(path);
    }
  }

  Future<void> seek(Duration position) async {
    if (_linux case final player?) {
      await player.seek(position);
    } else {
      await _standard!.seek(position);
    }
  }

  Future<void> play() async {
    if (_linux case final player?) {
      await player.resume();
    } else {
      await _standard!.play();
    }
  }

  Future<void> dispose() async {
    if (_linux case final player?) {
      await player.dispose();
    } else {
      await _standard!.dispose();
    }
  }
}

/// Available audio cue types.
enum AudioCue {
  send('assets/audio/send.wav'),
  receive('assets/audio/receive.wav'),
  toggle('assets/audio/toggle.wav'),
  success('assets/audio/success.wav'),
  error('assets/audio/error.wav');

  const AudioCue(this.assetPath);
  final String assetPath;
}

/// Provider for [AudioCueService]. Single instance per container;
/// audio players are disposed on container teardown.
final audioCueServiceProvider = Provider<AudioCueService>((ref) {
  final service = AudioCueService(
    backendGate: ref.watch(audioBackendGateProvider),
  );
  ref.onDispose(() => service.dispose());
  return service;
});
