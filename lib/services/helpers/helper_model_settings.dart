// SPDX-License-Identifier: MIT
import '../../features/models/data/repositories/model_repository.dart';

/// Settings for all helper models (chat naming, audio transcription,
/// audio playback).
///
/// Each helper has an enabled toggle and an optional model key in the
/// format "provider:modelId" (e.g. "openRouter:google/gemini-3-flash-preview").
class HelperModelSettings {
  static const defaultNamingKey = 'openRouter:google/gemini-3-flash-preview';
  final bool defaultNamingKeyChosen;

  // Older sync payloads included the default even for unrelated changes.
  bool get followsChat =>
      chatNamingModelKey == defaultNamingKey && !defaultNamingKeyChosen;

  /// Keep the selected catalogue row so the request uses its reasoning flag,
  /// even when the chat itself uses a different model.
  UnifiedModel? automaticNamingModel(
    UnifiedModel chat,
    Iterable<UnifiedModel> Function() catalog,
  ) {
    if (!followsChat || chat.provider == ApiProviderType.openRouter) {
      return null;
    }
    if (chat.provider == ApiProviderType.selfHosted) return chat;
    final small = chat.provider == ApiProviderType.google
        ? RegExp(r'^gemini-[0-9.]+-flash-lite$')
        : RegExp(r'^(gpt-[0-9.o]+(?:-codex)?|o[0-9]+)-(nano|mini)$');
    UnifiedModel? firstThinking;
    for (final model in catalog()) {
      if (model.provider != chat.provider || !small.hasMatch(model.id)) {
        continue;
      }
      if (!model.supportsReasoning) return model;
      firstThinking ??= model;
    }
    return firstThinking ?? chat;
  }

  final bool chatNamingEnabled;
  final String? chatNamingModelKey;

  final bool audioTranscriptionEnabled;
  final String? audioTranscriptionModelKey;

  final bool audioPlaybackEnabled;
  final String? audioPlaybackModelKey;

  const HelperModelSettings({
    this.chatNamingEnabled = true,
    this.chatNamingModelKey = defaultNamingKey,
    this.defaultNamingKeyChosen = false,
    this.audioTranscriptionEnabled = true,
    this.audioTranscriptionModelKey =
        'openRouter:google/gemini-3-flash-preview',
    this.audioPlaybackEnabled = true,
    this.audioPlaybackModelKey = 'openRouter:openai/gpt-audio-mini',
  });

  HelperModelSettings copyWith({
    bool? chatNamingEnabled,
    String? chatNamingModelKey,
    bool? audioTranscriptionEnabled,
    String? audioTranscriptionModelKey,
    bool? audioPlaybackEnabled,
    String? audioPlaybackModelKey,
  }) {
    return HelperModelSettings(
      defaultNamingKeyChosen: defaultNamingKeyChosen,
      chatNamingEnabled: chatNamingEnabled ?? this.chatNamingEnabled,
      chatNamingModelKey: chatNamingModelKey ?? this.chatNamingModelKey,
      audioTranscriptionEnabled:
          audioTranscriptionEnabled ?? this.audioTranscriptionEnabled,
      audioTranscriptionModelKey:
          audioTranscriptionModelKey ?? this.audioTranscriptionModelKey,
      audioPlaybackEnabled: audioPlaybackEnabled ?? this.audioPlaybackEnabled,
      audioPlaybackModelKey:
          audioPlaybackModelKey ?? this.audioPlaybackModelKey,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      if (defaultNamingKeyChosen) 'defaultNamingKeyChosen': true,
      'chatNamingEnabled': chatNamingEnabled,
      if (chatNamingModelKey != null) 'chatNamingModelKey': chatNamingModelKey,
      'audioTranscriptionEnabled': audioTranscriptionEnabled,
      if (audioTranscriptionModelKey != null)
        'audioTranscriptionModelKey': audioTranscriptionModelKey,
      'audioPlaybackEnabled': audioPlaybackEnabled,
      if (audioPlaybackModelKey != null)
        'audioPlaybackModelKey': audioPlaybackModelKey,
    };
  }

  factory HelperModelSettings.fromJson(Map<String, dynamic> json) {
    // Handle both new format and legacy title_gen format
    if (json.containsKey('chatNamingEnabled')) {
      return HelperModelSettings(
        defaultNamingKeyChosen:
            json['defaultNamingKeyChosen'] == true &&
            json['chatNamingModelKey'] == defaultNamingKey,
        chatNamingEnabled: json['chatNamingEnabled'] as bool? ?? true,
        chatNamingModelKey: json['chatNamingModelKey'] as String?,
        audioTranscriptionEnabled:
            json['audioTranscriptionEnabled'] as bool? ?? true,
        audioTranscriptionModelKey:
            json['audioTranscriptionModelKey'] as String?,
        audioPlaybackEnabled: json['audioPlaybackEnabled'] as bool? ?? true,
        audioPlaybackModelKey: json['audioPlaybackModelKey'] as String?,
      );
    }

    // Legacy format: { enabled: bool, modelKey: String? }
    return HelperModelSettings(
      chatNamingEnabled: json['enabled'] as bool? ?? true,
      chatNamingModelKey: json['modelKey'] as String?,
    );
  }
}
