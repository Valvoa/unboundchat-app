// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../analytics/engagement_analytics_service.dart';
import 'text_to_speech_service.dart';

/// Provider for the text-to-speech service (local device TTS)
final textToSpeechServiceProvider = Provider<TextToSpeechService>((ref) {
  final service = TextToSpeechService(
    engagement: ref.watch(engagementAnalyticsServiceProvider),
  );
  ref.onDispose(() => service.dispose());
  return service;
});
