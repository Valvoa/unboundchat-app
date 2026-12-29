// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/audio/audio_cue_service.dart';

/// Riverpod provider for audio cue enable/disable state.
///
/// Reads the initial state from [audioCueServiceProvider] and persists
/// changes back to SharedPreferences via the service.
final audioCueEnabledProvider = NotifierProvider<AudioCueNotifier, bool>(
  AudioCueNotifier.new,
);

class AudioCueNotifier extends Notifier<bool> {
  late AudioCueService _service;

  @override
  bool build() {
    _service = ref.watch(audioCueServiceProvider);
    return _service.enabled;
  }

  Future<void> toggle() async {
    final newValue = !state;
    state = newValue;
    await _service.setEnabled(newValue);
    // Play a sample cue when enabling so user hears the effect
    if (newValue) {
      await _service.playToggle();
    }
  }

  Future<void> setEnabled(bool value) async {
    state = value;
    await _service.setEnabled(value);
  }
}
