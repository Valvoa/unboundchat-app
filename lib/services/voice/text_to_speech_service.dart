// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_tts/flutter_tts.dart';

import '../analytics/engagement_analytics_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'linux_speech_dispatcher.dart';

/// Service for handling text-to-speech synthesis
class TextToSpeechService {
  TextToSpeechService({
    EngagementAnalyticsService? engagement,
    FlutterTts? nativeTts,
  }) : _engagement = engagement,
       _tts = nativeTts ?? (Platform.isLinux ? null : FlutterTts()) {
    _linux = _tts == null
        ? LinuxSpeechDispatcher(
            onStart: () => _isSpeaking = true,
            onCompletion: () => _isSpeaking = false,
            onCancel: () => _isSpeaking = false,
            onError: (error) {
              _isSpeaking = false;
              _isInitialized = false;
              AppLogger.instance.event(
                LogEvents.uiDeviceSpeechDegraded,
                fields: {'phase': LogValue.token('linux_callback')},
                error: error,
              );
            },
          )
        : null;
  }

  final FlutterTts? _tts;
  late final LinuxSpeechDispatcher? _linux;
  bool _disposed = false;
  final EngagementAnalyticsService? _engagement;
  bool _isInitialized = false;
  bool _isSpeaking = false;
  bool _nativeSpeechRequested = false;
  Future<void>? _nativeStopping;

  /// Whether TTS is currently speaking
  bool get isSpeaking => _linux?.isSpeaking ?? _isSpeaking;

  /// Whether TTS is available
  bool get isAvailable => _isInitialized;

  /// Initialize the text-to-speech service
  Future<void> initialize() async {
    if (_isInitialized || _disposed) return;

    try {
      if (_linux != null) {
        await _linux.initialize();
        _isInitialized = !_disposed;
        return;
      }
      final tts = _tts!;
      // Set up handlers
      tts.setStartHandler(() {
        if (!_disposed && _nativeSpeechRequested) _isSpeaking = true;
      });

      tts.setCompletionHandler(() {
        _nativeSpeechRequested = false;
        _isSpeaking = false;
      });

      tts.setCancelHandler(() {
        _nativeSpeechRequested = false;
        _isSpeaking = false;
      });

      tts.setErrorHandler((_) {
        AppLogger.instance.event(
          LogEvents.uiDeviceSpeechDegraded,
          fields: {'phase': LogValue.token('native_callback')},
        );
        _nativeSpeechRequested = false;
        _isSpeaking = false;
      });

      // Configure defaults
      await tts.setVolume(1.0);
      await tts.setSpeechRate(0.5);
      await tts.setPitch(1.0);

      // Set default language
      await tts.setLanguage('en-US');

      _isInitialized = !_disposed;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiDeviceSpeechInitDegraded,
        error: e,
        localErrorDetail: true,
      );
    }
  }

  /// Get available languages
  Future<List<String>> getLanguages() async {
    if (!_isInitialized) {
      await initialize();
    }
    if (_linux != null) return _linux.getLanguages();
    final languages = await _tts!.getLanguages;
    if (languages is List) {
      return languages.cast<String>();
    }
    return [];
  }

  /// Get available voices
  Future<List<TtsVoice>> getVoices() async {
    if (!_isInitialized) {
      await initialize();
    }
    if (_linux != null) {
      return (await _linux.getVoices())
          .map((voice) => TtsVoice(name: voice.name, locale: voice.locale))
          .toList(growable: false);
    }
    final voices = await _tts!.getVoices;
    if (voices is List) {
      return voices.map((v) {
        if (v is Map) {
          return TtsVoice(
            name: v['name']?.toString() ?? 'Unknown',
            locale: v['locale']?.toString() ?? 'en-US',
          );
        }
        return TtsVoice(name: v.toString(), locale: 'en-US');
      }).toList();
    }
    return [];
  }

  /// Set the language for speech
  Future<void> setLanguage(String language) async {
    if (_linux != null) return _linux.setLanguage(language);
    await _tts!.setLanguage(language);
  }

  /// Set the voice by name
  Future<void> setVoice(String voiceName, String locale) async {
    if (_linux != null) return _linux.setVoice(voiceName, locale);
    await _tts!.setVoice({'name': voiceName, 'locale': locale});
  }

  /// Set the speech rate (0.0 to 1.0)
  Future<void> setSpeechRate(double rate) async {
    if (_linux != null) return _linux.setSpeechRate(rate);
    await _tts!.setSpeechRate(rate.clamp(0.0, 1.0));
  }

  /// Set the pitch (0.5 to 2.0)
  Future<void> setPitch(double pitch) async {
    if (_linux != null) return _linux.setPitch(pitch);
    await _tts!.setPitch(pitch.clamp(0.5, 2.0));
  }

  /// Set the volume (0.0 to 1.0)
  Future<void> setVolume(double volume) async {
    if (_linux != null) return _linux.setVolume(volume);
    await _tts!.setVolume(volume.clamp(0.0, 1.0));
  }

  /// Speak the given text
  Future<void> speak(String text) async {
    if (!_isInitialized) {
      await initialize();
    }

    if (text.isEmpty) return;

    // Stop any current speech
    if (_isSpeaking || _nativeSpeechRequested || _nativeStopping != null) {
      await stop();
    }

    // Track voice output feature usage
    _engagement?.recordFeatureDetached('voice_output');

    if (_disposed) throw StateError('Speech service is disposed.');
    if (_linux != null) {
      _isSpeaking = true;
      try {
        await _linux.speak(text);
      } catch (error) {
        _isSpeaking = false;
        rethrow;
      }
      return;
    }
    // Native acknowledgement can precede speak.onStart. Retain the pending
    // utterance until completion or the actual Stop receipt, so a caller cannot
    // infer quiescence from a callback that has not arrived yet.
    _nativeSpeechRequested = true;
    _isSpeaking = true;
    try {
      if (await _tts!.speak(text) != 1) {
        throw StateError('Native speech start was not acknowledged.');
      }
    } on Object {
      _nativeSpeechRequested = false;
      _isSpeaking = false;
      rethrow;
    }
  }

  /// Stop speaking
  Future<void> stop() async {
    if (_linux != null) {
      await _linux.stop();
      _isSpeaking = false;
      return;
    }
    await (_nativeStopping ??= _stopNative().whenComplete(() {
      _nativeStopping = null;
    }));
  }

  Future<void> _stopNative() async {
    // Revoke callbacks before yielding. A failed Stop still propagates and
    // retains the previous speaking state for the owner's cleanup retry.
    _nativeSpeechRequested = false;
    if (await _tts!.stop() != 1) {
      throw StateError('Native speech Stop was not acknowledged.');
    }
    _isSpeaking = false;
  }

  /// Pause speaking
  Future<void> pause() async {
    if (_linux != null) return _linux.pause();
    await _tts!.pause();
  }

  Future<void>? _closing;

  /// Stop owned speech before the desktop process exits.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _disposed = true;
    _isInitialized = false;
    _isSpeaking = false;
    _nativeSpeechRequested = false;
    if (_linux != null) {
      await _linux.dispose();
    } else {
      await stop();
    }
  }

  /// Clean up resources when the provider is disposed.
  void dispose() {
    unawaited(
      close().catchError((Object error) {
        AppLogger.instance.event(
          LogEvents.uiDeviceSpeechDegraded,
          fields: {'phase': LogValue.token('dispose')},
          error: error,
        );
      }),
    );
  }
}

/// Represents a TTS voice
class TtsVoice {
  final String name;
  final String locale;

  TtsVoice({required this.name, required this.locale});

  @override
  String toString() => '$name ($locale)';
}
