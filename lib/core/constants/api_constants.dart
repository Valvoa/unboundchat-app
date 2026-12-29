// SPDX-License-Identifier: MIT
import '../config/backend_build_profile.dart';

class ApiConstants {
  ApiConstants._();

  // OpenRouter
  static const openRouterBaseUrl = 'https://openrouter.ai/api/v1';
  static const openRouterModelsEndpoint =
      '/models/user'; // Filtered by user's provider preferences
  static const openRouterChatEndpoint = '/chat/completions';
  static const openRouterKeyEndpoint = '/key'; // For balance/usage info
  static const openRouterZdrEndpoint =
      '/endpoints/zdr'; // Zero Data Retention models

  // Free Tier Proxy (Supabase Edge Function)
  static String get freeTierProxyBaseUrl =>
      '${BackendBuildProfile.selected.supabaseUrl}'
      '/functions/v1/free-tier-proxy';

  // OpenAI
  static const openAiBaseUrl = 'https://api.openai.com/v1';

  // Google
  static const googleBaseUrl =
      'https://generativelanguage.googleapis.com/v1beta';

  // Public, bounded support boundary shared with the website. Native support
  // remains anonymous; the channel header is classification, not authority.
  static String get supportEndpoint =>
      BackendBuildProfile.selected.supportEndpoint;

  // Timeouts
  static const connectionTimeout = Duration(seconds: 30);
  static const receiveTimeout = Duration(seconds: 120);
}
