// SPDX-License-Identifier: MIT
import '../../core/config/backend_build_profile.dart';

/// Low-cardinality tokens for navigation and HTTP diagnostics.
///
/// Every fallback is a fixed token. Unknown input is never partially retained,
/// because a future path segment may contain a conversation title, object key,
/// or user-configured infrastructure name.
abstract final class TelemetryBreadcrumbNormalizer {
  static const String routeFallback = 'route.other';
  static const String endpointFallback = 'endpoint.other';
  static const String hostFallback = 'user_configured';

  static String routeToken(String? routeName) {
    // Final event scrubbing sees the tokens emitted by breadcrumb admission.
    if (switch (routeName) {
      'route.home' ||
      'chat.new' ||
      'chat.detail' ||
      'search' ||
      'settings' ||
      'settings.logs' ||
      'models' ||
      'subscription' ||
      'projects' ||
      'tasks' ||
      'assistant' ||
      routeFallback => true,
      _ => false,
    }) {
      return routeName!;
    }
    final uri = routeName == null ? null : Uri.tryParse(routeName);
    final path = uri?.path;
    if (path == null) return routeFallback;

    return switch (path) {
      '/' => 'route.home',
      '/chat/new' => 'chat.new',
      '/search' => 'search',
      '/settings' => 'settings',
      '/settings/logs' => 'settings.logs',
      '/models' => 'models',
      '/subscription' => 'subscription',
      '/projects' => 'projects',
      '/tasks' => 'tasks',
      '/assistant' => 'assistant',
      _ when RegExp(r'^/chat/[0-9]+$').hasMatch(path) => 'chat.detail',
      _ => routeFallback,
    };
  }

  static String httpHostToken(String host) {
    final profile = BackendBuildProfile.selected;
    final configuredHosts = <String, String>{
      if (profile.supabaseUrl.isNotEmpty)
        Uri.parse(profile.supabaseUrl).host: 'supabase',
      if (profile.updateManifestUrl.isNotEmpty)
        Uri.parse(profile.updateManifestUrl).host: 'update',
      if (profile.hermesRelayOrigin case final origin?)
        Uri.parse(origin).host: 'hermes_relay',
      if (profile.releaseOrigin.isNotEmpty)
        Uri.parse(profile.releaseOrigin).host: 'update_release',
    };
    final configured = configuredHosts[host.toLowerCase()];
    if (configured != null) return configured;
    return switch (host.toLowerCase()) {
      'openrouter.ai' => 'openrouter',
      'api.openai.com' => 'openai',
      'chatgpt.com' => 'chatgpt',
      'generativelanguage.googleapis.com' => 'gemini',
      'mermaid.ink' => 'mermaid',
      'api.revenuecat.com' => 'revenuecat',
      _ => hostFallback,
    };
  }

  static String httpPathToken(Uri uri) {
    final host = httpHostToken(uri.host);
    final segments = uri.pathSegments;

    switch (host) {
      case 'openrouter':
        return _openRouterEndpoint(segments);
      case 'openai':
        return _openAiEndpoint(segments);
      case 'gemini':
        return _geminiEndpoint(segments);
      case 'chatgpt':
        return _matches(segments, const ['backend-api', 'codex', 'responses'])
            ? 'codex.responses'
            : endpointFallback;
      case 'mermaid':
        return segments.length == 2 && segments.first == 'svg'
            ? 'mermaid.render'
            : endpointFallback;
      case 'supabase':
        return _supabaseEndpoint(segments);
      case 'update':
        if (_matches(segments, const ['updates', 'latest.json'])) {
          return 'update.manifest';
        }
        if (_matches(segments, const ['terms'])) return 'legal.terms';
        if (_matches(segments, const ['privacy'])) return 'legal.privacy';
        return endpointFallback;
      case 'update_release':
        return segments.length == 2 &&
                RegExp(r'^v[0-9]+\.[0-9]+\.[0-9]+$').hasMatch(segments[0]) &&
                segments[1] == 'UnboundChat-Setup.exe'
            ? 'update.installer'
            : endpointFallback;
      case 'revenuecat':
        return segments.length == 3 &&
                segments[0] == 'v1' &&
                segments[1] == 'subscribers'
            ? 'revenuecat.subscriber'
            : endpointFallback;
      default:
        return _selfHostedEndpoint(segments);
    }
  }

  static String _openRouterEndpoint(List<String> segments) {
    if (_matches(segments, const ['api', 'v1', 'models'])) {
      return 'openrouter.models';
    }
    if (_matches(segments, const ['api', 'v1', 'models', 'user'])) {
      return 'openrouter.models_user';
    }
    if (_matches(segments, const ['api', 'v1', 'endpoints', 'zdr'])) {
      return 'openrouter.zdr';
    }
    if (_matches(segments, const ['api', 'v1', 'chat', 'completions'])) {
      return 'openrouter.chat';
    }
    if (_matches(segments, const ['api', 'v1', 'key'])) {
      return 'openrouter.key';
    }
    if (_matches(segments, const ['api', 'v1', 'generation'])) {
      return 'openrouter.generation';
    }
    return endpointFallback;
  }

  static String _openAiEndpoint(List<String> segments) {
    if (_matches(segments, const ['v1', 'models'])) return 'openai.models';
    if (_matches(segments, const ['v1', 'chat', 'completions'])) {
      return 'openai.chat';
    }
    if (_matches(segments, const ['v1', 'audio', 'transcriptions'])) {
      return 'openai.transcription';
    }
    if (_matches(segments, const ['v1', 'audio', 'speech'])) {
      return 'openai.speech';
    }
    return endpointFallback;
  }

  static String _geminiEndpoint(List<String> segments) {
    if (_matches(segments, const ['v1beta', 'models'])) {
      return 'gemini.models';
    }
    if (segments.length != 3 ||
        segments[0] != 'v1beta' ||
        segments[1] != 'models') {
      return endpointFallback;
    }
    final operation = segments[2];
    if (operation.endsWith(':generateContent')) return 'gemini.generate';
    if (operation.endsWith(':streamGenerateContent')) {
      return 'gemini.stream';
    }
    return endpointFallback;
  }

  static String _supabaseEndpoint(List<String> segments) {
    const prefix = ['functions', 'v1', 'free-tier-proxy'];
    final endpoint = _startsWith(segments, prefix)
        ? segments.sublist(prefix.length)
        : segments;
    if (_matches(endpoint, const ['admission'])) return 'free_tier.admission';
    if (_matches(endpoint, const ['status'])) return 'free_tier.status';
    if (_matches(endpoint, const ['models']) ||
        _matches(endpoint, const ['models', 'user'])) {
      return 'free_tier.models';
    }
    if (_matches(endpoint, const ['chat', 'completions'])) {
      return 'free_tier.chat';
    }
    return endpointFallback;
  }

  static String _selfHostedEndpoint(List<String> segments) {
    if (segments.isNotEmpty && segments.last == 'models') {
      return 'self_hosted.models';
    }
    if (segments.length >= 2 &&
        segments[segments.length - 2] == 'chat' &&
        segments.last == 'completions') {
      return 'self_hosted.chat';
    }
    return endpointFallback;
  }

  static bool _matches(List<String> actual, List<String> expected) {
    if (actual.length != expected.length) return false;
    for (var index = 0; index < actual.length; index++) {
      if (actual[index] != expected[index]) return false;
    }
    return true;
  }

  static bool _startsWith(List<String> actual, List<String> expected) {
    if (actual.length < expected.length) return false;
    for (var index = 0; index < expected.length; index++) {
      if (actual[index] != expected[index]) return false;
    }
    return true;
  }
}
