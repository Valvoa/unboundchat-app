// SPDX-License-Identifier: MIT
import '../api/gemini_service.dart' show GeminiException;
import '../api/openrouter/openrouter_errors.dart'
    show ApiErrorCode, OpenRouterException;
import '../api/self_hosted_service.dart' show SelfHostedException;

/// Classifies errors that should not create Sentry issue groups.
///
/// These errors are expected operational failures: provider rate limits,
/// offline/network interruptions, expired/reused auth sessions, Android
/// system-server restarts, and duplicate picker launches.
/// They still need local UI handling, but reporting them as crashes hides real
/// stability regressions.
class CrashReportClassifier {
  const CrashReportClassifier._();

  static String? suppressionReason(Object? error, [StackTrace? stackTrace]) {
    final providerReason = _providerSuppressionReason(error);
    if (providerReason != null) return providerReason;

    return suppressionReasonForTexts([
      error?.runtimeType.toString(),
      error?.toString(),
      stackTrace?.toString(),
    ]);
  }

  static bool shouldSuppress(Object? error, [StackTrace? stackTrace]) {
    return suppressionReason(error, stackTrace) != null;
  }

  static String? suppressionReasonForSentryException({
    String? type,
    String? value,
  }) {
    return suppressionReasonForTexts([type, value]);
  }

  static String? suppressionReasonForTexts(Iterable<String?> values) {
    final text = values
        .whereType<String>()
        .where((value) => value.trim().isNotEmpty)
        .join('\n')
        .toLowerCase();
    if (text.isEmpty) return null;

    if (_isTransientSupabaseAuth(text)) {
      return 'transient_supabase_auth_network_error';
    }
    if (_isExpectedSupabaseAuthSessionFailure(text)) {
      return 'expected_supabase_auth_session_failure';
    }
    if (_isExpectedOpenRouterFailure(text)) {
      return 'expected_openrouter_failure';
    }
    if (_isExpectedGeminiFailure(text)) {
      return 'expected_gemini_failure';
    }
    if (_isExpectedSelfHostedFailure(text)) {
      return 'expected_self_hosted_network_failure';
    }
    if (_isExpectedProviderHttpFailure(text)) {
      return 'expected_provider_http_failure';
    }
    if (_isAndroidSystemDeath(text)) {
      return 'android_system_server_died';
    }
    if (_isDuplicateImagePicker(text)) {
      return 'duplicate_image_picker_request';
    }

    return null;
  }

  static String? _providerSuppressionReason(Object? error) {
    if (error is OpenRouterException) {
      switch (error.code) {
        case ApiErrorCode.serviceUnavailable:
        case ApiErrorCode.timeout:
        case ApiErrorCode.networkError:
          return 'expected_openrouter_failure';
      }
    }

    if (error is GeminiException) {
      switch (error.code) {
        case 'auth_error':
        case 'rate_limit':
        case 'service_error':
        case 'timeout':
        case 'network_error':
          return 'expected_gemini_failure';
      }
    }

    if (error is SelfHostedException) {
      switch (error.code) {
        case 'api_error':
        case 'timeout':
        case 'auth_error':
        case 'not_found':
        case 'service_unavailable':
        case 'connection_refused':
        case 'network_error':
          return 'expected_self_hosted_network_failure';
      }
    }

    return null;
  }

  static bool _isTransientSupabaseAuth(String text) {
    if (!text.contains('authretryablefetchexception')) return false;
    return text.contains('socketexception') ||
        text.contains('host lookup') ||
        text.contains('clientexception') ||
        text.contains('connection abort') ||
        text.contains('connection reset') ||
        text.contains('connection refused') ||
        text.contains('network is unreachable') ||
        text.contains('timed out');
  }

  static bool _isExpectedSupabaseAuthSessionFailure(String text) {
    if (!text.contains('authapiexception')) return false;
    return text.contains('refresh_token_not_found') ||
        text.contains('refresh token not found') ||
        text.contains('refresh_token_already_used') ||
        text.contains('invalid refresh token: already used');
  }

  static bool _isExpectedOpenRouterFailure(String text) {
    if (!text.contains('openrouterexception')) return false;
    return text.contains('rate limit exceeded') ||
        text.contains('connection interrupted') ||
        text.contains('connection timeout') ||
        text.contains('response timeout') ||
        text.contains('network error') ||
        text.contains('service unavailable') ||
        text.contains('upstream error') ||
        text.contains('at capacity') ||
        text.contains('provider returned error');
  }

  static bool _isExpectedGeminiFailure(String text) {
    if (!text.contains('geminiexception')) return false;
    return text.contains('network error') ||
        text.contains('timeout') ||
        text.contains('timed out') ||
        text.contains('connection') ||
        text.contains('code: network_error') ||
        text.contains('rate limit') ||
        text.contains('service unavailable') ||
        text.contains('server error (5') ||
        text.contains('google api service error') ||
        text.contains('code: service_error') ||
        text.contains('invalid api key') ||
        text.contains('access denied');
  }

  static bool _isExpectedSelfHostedFailure(String text) {
    if (!text.contains('selfhostedexception')) return false;
    return text.contains('network error') ||
        text.contains('could not connect to server') ||
        text.contains('connection refused') ||
        text.contains('failed host lookup') ||
        text.contains('connection timed out') ||
        text.contains('response timed out') ||
        text.contains('server unavailable') ||
        text.contains('endpoint not found') ||
        text.contains('authentication failed') ||
        text.contains('request failed') ||
        text.contains('code=api_error') ||
        text.contains('code=timeout') ||
        text.contains('code=auth_error') ||
        text.contains('code=not_found') ||
        text.contains('code=service_unavailable');
  }

  static bool _isExpectedProviderHttpFailure(String text) {
    if (!text.contains('httpexception')) return false;
    return text.contains('connection closed while receiving data') &&
        (text.contains('openrouter.ai') ||
            text.contains('integrate.api.nvidia.com') ||
            text.contains('/chat/completions'));
  }

  static bool _isAndroidSystemDeath(String text) {
    return text.contains('deadsystemruntimeexception') ||
        text.contains('deadsystemexception');
  }

  static bool _isDuplicateImagePicker(String text) {
    return text.contains('platformexception') &&
        text.contains('already_active') &&
        text.contains('image picker is already active');
  }
}
