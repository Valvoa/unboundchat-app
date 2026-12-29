// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate, HttpException;
import 'dart:ui';

import 'package:dio/dio.dart';

import '../api_logging_interceptor.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/errors/provider_authentication.dart';
import '../../../core/utils/sensitive_data_redactor.dart';
import '../../../l10n/app_localizations.dart';
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnosis.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';

const _serviceUnavailableMessage =
    'The AI service is temporarily unavailable. Please try again later.';

/// Error codes for API errors.
class ApiErrorCode {
  static const String authError = 'auth_error';
  static const String paymentRequired = 'payment_required';
  static const String rateLimit = 'rate_limit';
  static const String serviceUnavailable = 'service_unavailable';
  static const String contextLength = 'context_length_exceeded';
  static const String contentPolicy = 'content_policy_violation';
  static const String modelNotFound = 'model_not_found';
  static const String invalidRequest = 'invalid_request';
  static const String timeout = 'timeout';
  static const String networkError = 'network_error';
  static const String apiError = 'api_error';
  static const String freeTierExhausted = 'free_tier_exhausted';
  static const String freeTierBusy = 'free_tier_busy';
  static const String freeTierClientLimit = 'free_tier_client_limit';
  static const String freeTierNamingLimit = 'free_tier_naming_limit';
  static const String freeTierAttachmentLimit = 'free_tier_attachment_limit';
  static const String freeTierBadRequest = 'free_tier_bad_request';
  static const String freeTierUnavailable = 'free_tier_unavailable';

  /// One stream event exceeded the size this client buffers. The provider
  /// accepted (and may have billed) the request, and a resend gets the same
  /// oversized event, so this is neither a lost connection nor retryable.
  static const String responseTooLarge = 'response_too_large';
}

/// Exception thrown by OpenRouter service.
class OpenRouterException
    with LoggableError
    implements Exception, ProviderCredentialRefusal {
  final String message;
  final String? code;
  final String? rawMessage;
  final int? statusCode;
  final String? rejectionReason;

  /// The embedded app credential failed, rather than a user-owned provider key.
  final bool isFreeTierAuthFailure;

  @override
  final bool credentialRejected;

  /// Fixed proxy vocabulary only, never upstream prose.
  final String? reasonDetail;

  /// A definite refusal of this model, distinct from a catalog outage.
  bool get isModelUnavailable =>
      (statusCode == 403 &&
          code == ApiErrorCode.freeTierBadRequest &&
          rejectionReason == 'model_unavailable') ||
      (statusCode == 404 && code == ApiErrorCode.modelNotFound);

  /// Only known temporary refusals establish that resubmission is safe.
  bool get isRetryableRefusal =>
      code == ApiErrorCode.rateLimit || code == ApiErrorCode.freeTierBusy;

  /// Diagnostic detail when the provider omitted an allowlisted proxy detail.
  String get unavailableReasonDetail =>
      reasonDetail ??
      (code == ApiErrorCode.freeTierBadRequest
          ? 'unspecified'
          : 'model_not_found');

  /// How long the server asked the client to wait (`Retry-After`), bounded
  /// by [parseRetryAfter]; null when it named no readable wait.
  final Duration? retryAfter;

  /// OpenRouter refused this own-key request with its documented, completely
  /// read JSON error before any output, which it documents as not charged.
  final bool rejectedBeforeOutput;

  OpenRouterException(
    this.message, {
    this.code,
    this.rawMessage,
    this.statusCode,
    this.rejectionReason,
    this.isFreeTierAuthFailure = false,
    this.credentialRejected = false,
    this.reasonDetail,
    this.retryAfter,
    this.rejectedBeforeOutput = false,
  });

  /// Carries app-credential context through HTTP and streamed refusals alike.
  OpenRouterException forFreeTier() =>
      code != ApiErrorCode.authError || isFreeTierAuthFailure
      ? this
      : OpenRouterException(
          message,
          code: code,
          rawMessage: rawMessage,
          statusCode: statusCode,
          rejectionReason: rejectionReason,
          isFreeTierAuthFailure: true,
          credentialRejected: credentialRejected,
          reasonDetail: reasonDetail,
          retryAfter: retryAfter,
          rejectedBeforeOutput: rejectedBeforeOutput,
        );

  /// The same error without the refusal proof, for a call whose earlier
  /// attempts did not all end in a proven refusal.
  OpenRouterException _withoutRefusalProof() => !rejectedBeforeOutput
      ? this
      : OpenRouterException(
          message,
          code: code,
          rawMessage: rawMessage,
          statusCode: statusCode,
          rejectionReason: rejectionReason,
          isFreeTierAuthFailure: isFreeTierAuthFailure,
          credentialRejected: credentialRejected,
          reasonDetail: reasonDetail,
          retryAfter: retryAfter,
        );

  /// Context the free-tier wire projection could not reduce further.
  bool get isFreeTierContextOverflow =>
      code == ApiErrorCode.contextLength &&
      (rejectionReason == 'conversation_size' ||
          rejectionReason == 'input_limit');

  @override
  String get errorCode => switch (code) {
    ApiErrorCode.authError => AppErrorCode.providerAuthenticationFailed,
    ApiErrorCode.paymentRequired => AppErrorCode.providerPaymentRequired,
    ApiErrorCode.rateLimit => AppErrorCode.providerRateLimited,
    ApiErrorCode.serviceUnavailable => AppErrorCode.providerServiceUnavailable,
    ApiErrorCode.contextLength => AppErrorCode.providerContextLengthExceeded,
    ApiErrorCode.contentPolicy => AppErrorCode.providerContentPolicyViolation,
    ApiErrorCode.modelNotFound => AppErrorCode.providerModelNotFound,
    ApiErrorCode.invalidRequest => AppErrorCode.providerInvalidRequest,
    ApiErrorCode.timeout => AppErrorCode.providerTimeout,
    ApiErrorCode.networkError => AppErrorCode.providerNetworkError,
    ApiErrorCode.apiError => AppErrorCode.providerApiError,
    ApiErrorCode.freeTierExhausted => AppErrorCode.providerFreeTierExhausted,
    ApiErrorCode.freeTierBusy => AppErrorCode.providerFreeTierBusy,
    ApiErrorCode.freeTierClientLimit =>
      AppErrorCode.providerFreeTierClientLimit,
    ApiErrorCode.freeTierNamingLimit =>
      AppErrorCode.providerFreeTierNamingLimit,
    ApiErrorCode.freeTierAttachmentLimit =>
      AppErrorCode.providerFreeTierAttachmentLimit,
    ApiErrorCode.freeTierBadRequest when isModelUnavailable =>
      AppErrorCode.providerModelNotFound,
    ApiErrorCode.freeTierBadRequest => AppErrorCode.providerFreeTierBadRequest,
    ApiErrorCode.freeTierUnavailable =>
      AppErrorCode.providerFreeTierUnavailable,
    ApiErrorCode.responseTooLarge => AppErrorCode.apiSseProtocolViolation,
    _ => AppErrorCode.apiUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    if (code case final code?) 'providerCode': LogValue.token(code),
    'reason': LogValue.token(
      isFreeTierAuthFailure
          ? 'app_verification_failed'
          : rejectionReason ??
                switch (code) {
                  ApiErrorCode.paymentRequired => 'payment_required',
                  ApiErrorCode.rateLimit => 'rate_limited',
                  ApiErrorCode.serviceUnavailable => 'provider_unavailable',
                  ApiErrorCode.timeout => 'deadline_unknown',
                  ApiErrorCode.apiError => 'provider_response_failed',
                  _ => 'provider_rejected',
                },
    ),
    if (reasonDetail case final detail?) 'reasonDetail': LogValue.token(detail),
    if (statusCode case final statusCode?)
      'statusCode': LogValue.number(statusCode),
    if (retryAfter case final retryAfter?)
      'retryAfterMs': LogValue.elapsed(retryAfter),
  };

  /// Get a user-friendly error message.
  String get userMessage {
    switch (code) {
      case ApiErrorCode.authError:
        if (isFreeTierAuthFailure) {
          return _currentLocalizations.freeTierAppVerificationError;
        }
        return 'Invalid API key. Please check your API key in settings.';
      case ApiErrorCode.paymentRequired:
        return 'Insufficient credits. Please add credits to your OpenRouter account.';
      case ApiErrorCode.rateLimit:
        return 'Too many requests. Please wait a moment and try again.';
      case ApiErrorCode.serviceUnavailable:
        return _serviceUnavailableMessage;
      case ApiErrorCode.contextLength:
        return 'Your message is too long for this model. Try using a shorter message or a model with a larger context window.';
      case ApiErrorCode.contentPolicy:
        return 'Your request was blocked due to content policy. Please modify your message and try again.';
      case ApiErrorCode.modelNotFound:
        return 'The selected model is not available. Please choose a different model.';
      case ApiErrorCode.invalidRequest:
        final detail = (rawMessage ?? message);
        final boundedDetail = detail
            .substring(0, detail.length.clamp(0, 4096))
            .toLowerCase();
        final unsupported =
            boundedDetail.contains('not support') ||
            boundedDetail.contains('unsupported');
        if (unsupported &&
            (boundedDetail.contains('tool') ||
                boundedDetail.contains('function calling'))) {
          return _currentLocalizations.agentUnsupportedModelTools;
        }
        if (unsupported &&
            (boundedDetail.contains('image') ||
                boundedDetail.contains('vision') ||
                boundedDetail.contains('multimodal'))) {
          return _currentLocalizations.fileNotSupportedByModel;
        }
        return 'Invalid request. Please try again with different settings.';
      case ApiErrorCode.timeout:
        return 'Request timed out. Please check your connection and try again.';
      case ApiErrorCode.networkError:
        return 'Network error. Please check your internet connection.';
      case ApiErrorCode.freeTierExhausted:
        return _currentLocalizations.freeTierExhaustedError;
      case ApiErrorCode.freeTierBusy:
        return _currentLocalizations.freeTierBusyError;
      case ApiErrorCode.freeTierClientLimit:
        return _currentLocalizations.freeTierClientLimitError;
      case ApiErrorCode.freeTierNamingLimit:
        return _serviceUnavailableMessage;
      case ApiErrorCode.freeTierAttachmentLimit:
        return _currentLocalizations.chatContextTooLarge;
      case ApiErrorCode.freeTierBadRequest:
      case ApiErrorCode.freeTierUnavailable:
        return _currentLocalizations.freeTierUnavailableError;
      default:
        return message;
    }
  }

  @override
  String toString() => 'OpenRouterException: $message';
}

AppLocalizations get _currentLocalizations {
  final locale = PlatformDispatcher.instance.locale;
  final supportedLocale = AppLocalizations.delegate.isSupported(locale)
      ? locale
      : const Locale('en');
  return lookupAppLocalizations(supportedLocale);
}

/// Detect a specific [ApiErrorCode] from the error message content,
/// optional error code, and optional HTTP status code.
String detectErrorCode(String message, String? errorCode, int? statusCode) {
  if (errorCode == ApiErrorCode.freeTierBadRequest ||
      errorCode == ApiErrorCode.freeTierExhausted ||
      errorCode == ApiErrorCode.freeTierBusy ||
      errorCode == ApiErrorCode.freeTierClientLimit ||
      errorCode == ApiErrorCode.freeTierNamingLimit ||
      errorCode == ApiErrorCode.freeTierUnavailable) {
    return errorCode!;
  }

  // SSE error frames use these same numeric statuses inside a successful HTTP
  // response. Prose varies by provider and cannot override a known refusal.
  final statusCodeCategory = switch (statusCode ?? 0) {
    401 || 403 => ApiErrorCode.authError,
    402 => ApiErrorCode.paymentRequired,
    408 || 504 => ApiErrorCode.timeout,
    429 => ApiErrorCode.rateLimit,
    >= 500 => ApiErrorCode.serviceUnavailable,
    _ => null,
  };
  if (statusCodeCategory != null) return statusCodeCategory;

  final lowerMessage = message.toLowerCase();

  // Check for context length errors.
  if (lowerMessage.contains('context') &&
      (lowerMessage.contains('length') ||
          lowerMessage.contains('too long') ||
          lowerMessage.contains('exceed'))) {
    return ApiErrorCode.contextLength;
  }
  if (lowerMessage.contains('maximum context') ||
      lowerMessage.contains('token limit')) {
    return ApiErrorCode.contextLength;
  }

  // Check for content policy violations.
  if (lowerMessage.contains('content policy') ||
      lowerMessage.contains('content_policy') ||
      lowerMessage.contains('safety') ||
      lowerMessage.contains('blocked') ||
      lowerMessage.contains('moderation') ||
      lowerMessage.contains('not allowed')) {
    return ApiErrorCode.contentPolicy;
  }

  // Check for model not found.
  if (lowerMessage.contains('model not found') ||
      lowerMessage.contains('model_not_found') ||
      lowerMessage.contains('invalid model')) {
    return ApiErrorCode.modelNotFound;
  }

  // Check for rate limiting.
  if (lowerMessage.contains('rate limit') ||
      lowerMessage.contains('too many requests')) {
    return ApiErrorCode.rateLimit;
  }

  // Check for payment/credits.
  if (lowerMessage.contains('credit') ||
      lowerMessage.contains('balance') ||
      lowerMessage.contains('payment') ||
      lowerMessage.contains('billing')) {
    return ApiErrorCode.paymentRequired;
  }

  // Use provided error code if available.
  if (errorCode != null) {
    if (errorCode.contains('invalid') || errorCode.contains('request')) {
      return ApiErrorCode.invalidRequest;
    }
    if (errorCode.contains('context') || errorCode.contains('length')) {
      return ApiErrorCode.contextLength;
    }
    if (errorCode.contains('content') ||
        errorCode.contains('policy') ||
        errorCode.contains('moderation')) {
      return ApiErrorCode.contentPolicy;
    }
  }

  if (statusCode == 400 || statusCode == 422) {
    return ApiErrorCode.invalidRequest;
  }
  if (statusCode == 404) {
    return ApiErrorCode.modelNotFound;
  }

  return ApiErrorCode.apiError;
}

/// The longest wait one `Retry-After` may impose on a request.
const maxRetryAfter = Duration(seconds: 60);

/// The most whole seconds a [Duration] holds; one more overflows into a
/// negative or a misleading wait.
const maxDurationSeconds = 9223372036854;

/// Reads a `Retry-After` header: delay-seconds or an HTTP-date (RFC 9110
/// section 10.2.3), bounded to 0-[bound].
///
/// Returns null when the header is absent, repeated or unreadable, so the
/// caller keeps its own backoff. A null [bound] reads the whole wait to show
/// it, never to sleep on it; a number past [maxDurationSeconds] is then null.
Duration? parseRetryAfter(
  Headers? headers, {
  DateTime? now,
  Duration? bound = maxRetryAfter,
}) {
  final values = headers?['retry-after'];
  if (values == null || values.length != 1) return null;
  final value = values.single.trim();
  if (RegExp(r'^[0-9]+$').hasMatch(value)) {
    final seconds = int.tryParse(value);
    // More digits than an int holds is still a wait past the bound.
    return seconds == null || seconds > (bound?.inSeconds ?? maxDurationSeconds)
        ? bound
        : Duration(seconds: seconds);
  }
  final DateTime target;
  try {
    target = HttpDate.parse(value);
  } on HttpException catch (error) {
    AppLogger.instance.event(
      LogEvents.apiProviderDegraded,
      fields: {
        'operation': LogValue.token('retry_after'),
        'reason': LogValue.token('retry_after_unreadable'),
      },
      error: error,
    );
    return null;
  }
  final wait = target.difference(now ?? DateTime.now());
  return wait.isNegative
      ? Duration.zero
      : bound != null && wait > bound
      ? bound
      : wait;
}

/// A denied own-key stream retains the legacy provider error surface while
/// carrying a distinct failure diagnosis.
final class OpenRouterHttpAccessDenied extends OpenRouterException {
  OpenRouterHttpAccessDenied({
    required super.rawMessage,
    required super.retryAfter,
  }) : super('Invalid API key', code: ApiErrorCode.authError, statusCode: 403);

  @override
  String get errorCode => AppErrorCode.providerApiError;

  @override
  Map<String, LogValue> get fields => {
    ...super.fields,
    'reason': LogValue.token(directProviderAccessDeniedDiagnosis.reason),
  };
}

/// Keeps the refusal proof on a call's error only when every attempt of the
/// call ended in a proven refusal before any request was accepted. Output
/// needs an accepted request, so no attempt yielded a chunk either.
final class OpenRouterRefusalChain {
  OpenRouterRefusalChain(this._accepted);

  final bool Function() _accepted;
  bool _unproven = false;

  /// Transforms one attempt's stream: its error is forwarded, stripped of the
  /// proof once any attempt of the call, this one included, was not a proven
  /// refusal.
  StreamTransformer<T, T> attempt<T>() => StreamTransformer.fromHandlers(
    handleError: (error, stack, sink) {
      _unproven =
          _unproven ||
          _accepted() ||
          error is! OpenRouterException ||
          !error.rejectedBeforeOutput;
      sink.addError(
        _unproven && error is OpenRouterException
            ? error._withoutRefusalProof()
            : error,
        stack,
      );
    },
  );
}

/// Convert a Dio transport/API failure into an [OpenRouterException].
OpenRouterException handleOpenRouterDioError(
  DioException e, {
  bool freeTier = false,
}) {
  return _buildOpenRouterDioError(e, dataOverride: null, freeTier: freeTier);
}

/// Convert a Dio failure into an [OpenRouterException], reading streamed
/// error bodies first when [ResponseType.stream] was used.
Future<OpenRouterException> handleOpenRouterDioErrorAsync(
  DioException e, {
  bool freeTier = false,
}) async {
  OpenRouterException? error;
  try {
    final data = e.response?.data;
    final body = data is ResponseBody ? await _readResponseBody(data) : null;
    return error = _buildOpenRouterDioError(
      e,
      dataOverride: body?.text,
      freeTier: freeTier,
      directStream:
          !freeTier && e.requestOptions.responseType == ResponseType.stream,
      bodyCompleteUtf8: body?.completeUtf8 ?? false,
    );
  } finally {
    // Report only discriminators established by this parser. The HTTP event
    // still has the status if parsing could not supply a discriminator.
    ApiLoggingInterceptor.completeStreamFailure(
      e,
      modelUnavailable:
          error?.statusCode == 403 &&
          error?.code == ApiErrorCode.freeTierBadRequest &&
          error?.rejectionReason == 'model_unavailable',
      parsedDiagnosis: switch (error) {
        OpenRouterHttpAccessDenied() => directProviderAccessDeniedDiagnosis,
        OpenRouterException(credentialRejected: true) when !freeTier =>
          providerKeyRejectionDiagnosis,
        _ => null,
      },
    );
  }
}

OpenRouterException _buildOpenRouterDioError(
  DioException e, {
  required Object? dataOverride,
  required bool freeTier,
  bool directStream = false,
  bool bodyCompleteUtf8 = false,
}) {
  final logger = AppLogger.instance;
  if (e.error case final OpenRouterException refusal) {
    final error = refusal._withoutRefusalProof();
    return freeTier ? error.forFreeTier() : error;
  }

  if (e.response != null) {
    final statusCode = e.response!.statusCode;
    final directStreamForbidden = directStream && statusCode == 403;
    final retryAfter = parseRetryAfter(e.response!.headers);
    final data = dataOverride ?? e.response!.data;
    final parsedData = _tryDecodeJson(data);
    // OpenRouter documents these pre-output statuses as its JSON error whose
    // code equals the status, and an error with no output as not charged.
    // A partial read proves nothing, even when its prefix decodes.
    final documentedError = parsedData is Map ? parsedData['error'] : null;
    final rejectedBeforeOutput =
        !freeTier &&
        e.type == DioExceptionType.badResponse &&
        bodyCompleteUtf8 &&
        const {400, 401, 402, 429, 502, 503}.contains(statusCode) &&
        documentedError is Map &&
        documentedError['code'] is int &&
        documentedError['code'] == statusCode &&
        documentedError['message'] is String;

    String message = 'Request failed';
    String? errorCode;
    if (parsedData is Map && parsedData['error'] != null) {
      final error = parsedData['error'];
      if (error is Map) {
        final Object? code = error['code'];
        if (!directStreamForbidden || code is String) {
          errorCode = code?.toString();
        }
        message = switch (error) {
          {'message': final String text} when text != 'Request failed' => text,
          {'reason': final String text} => text,
          {'type': final String text} => text,
          _ => directStreamForbidden ? message : error.toString(),
        };
      } else if (error is String) {
        message = error;
      }
    } else if (parsedData is Map && message == 'Request failed') {
      // Some errors have a top-level 'message' field.
      message = switch (parsedData['message']) {
        final String text => text,
        _ => directStreamForbidden ? message : parsedData.toString(),
      };
    } else if (data is String && data.isNotEmpty) {
      message = data;
    }
    if (parsedData is Map && errorCode == null) {
      final Object? code = parsedData['code'];
      if (!directStreamForbidden || code is String) {
        errorCode = code?.toString();
      }
    }
    // Only fixed proxy validation reasons may enter telemetry. Never forward
    // arbitrary upstream fields, even when they claim to be a reason code.
    const proxyReasons = {
      'admission_invalid',
      'admission_nonce_invalid',
      'body_invalid',
      'body_too_large',
      'model_invalid',
      'messages_invalid',
      'tools_invalid',
      'tool_choice_invalid',
      'plugins_invalid',
      'web_search_options_invalid',
      'provider_preferences_invalid',
      'input_limit',
      'model_unavailable',
      'upstream_invalid_request',
    };
    final reason = parsedData is Map ? parsedData['reason'] : null;
    final conversationOverflow =
        statusCode == 400 &&
        errorCode == ApiErrorCode.freeTierBadRequest &&
        reason == 'messages_invalid' &&
        parsedData is Map &&
        parsedData['reason_detail'] == 'conversation_size';
    final attachmentOverflow =
        statusCode == 400 &&
        errorCode == ApiErrorCode.freeTierBadRequest &&
        reason == 'messages_invalid' &&
        parsedData is Map &&
        const {
          'attachment_size',
          'attachment_total_size',
        }.contains(parsedData['reason_detail']);
    final rejectionReason = attachmentOverflow
        ? parsedData['reason_detail'] as String
        : conversationOverflow
        ? 'conversation_size'
        : errorCode == ApiErrorCode.freeTierBadRequest &&
              reason is String &&
              proxyReasons.contains(reason)
        ? reason
        : null;
    final detail = parsedData is Map ? parsedData['reason_detail'] : null;
    final reasonDetail =
        rejectionReason == 'model_unavailable' &&
            const {'not_in_catalog', 'upstream_not_found'}.contains(detail)
        ? detail as String
        : null;
    final safeMessage = SensitiveDataRedactor.redact(message);
    // Both 401 and 403 stay auth errors, but only this names the key itself.
    final credentialRejected = isCredentialRefusal(statusCode, parsedData);

    // Parse error code from message or code field.
    final detectedCode = isProviderKeyRejection(statusCode, parsedData)
        ? ApiErrorCode.authError
        : attachmentOverflow
        ? ApiErrorCode.freeTierAttachmentLimit
        : conversationOverflow
        ? ApiErrorCode.contextLength
        : detectErrorCode(safeMessage, errorCode, statusCode);

    final diagnosticCode = switch (detectedCode) {
      ApiErrorCode.freeTierExhausted ||
      ApiErrorCode.freeTierBusy ||
      ApiErrorCode.freeTierClientLimit ||
      ApiErrorCode.freeTierNamingLimit ||
      ApiErrorCode.freeTierAttachmentLimit ||
      ApiErrorCode.freeTierBadRequest ||
      ApiErrorCode.freeTierUnavailable => detectedCode,
      _ => switch (statusCode) {
        401 || 403 => ApiErrorCode.authError,
        402 => ApiErrorCode.paymentRequired,
        429 => ApiErrorCode.rateLimit,
        503 => ApiErrorCode.serviceUnavailable,
        _ => detectedCode,
      },
    };
    final denied =
        directStreamForbidden &&
            !credentialRejected &&
            detectedCode == ApiErrorCode.authError
        ? OpenRouterHttpAccessDenied(
            rawMessage: safeMessage,
            retryAfter: retryAfter,
          )
        : null;
    final diagnosticError =
        denied ??
        OpenRouterException(
          safeMessage,
          code: diagnosticCode,
          isFreeTierAuthFailure:
              freeTier && diagnosticCode == ApiErrorCode.authError,
          credentialRejected:
              credentialRejected && diagnosticCode == ApiErrorCode.authError,
          rawMessage: safeMessage,
          statusCode: statusCode,
          rejectionReason: rejectionReason,
          reasonDetail: reasonDetail,
          retryAfter: retryAfter,
        );
    logger.event(
      LogEvents.apiProviderDegraded,
      fields: {
        'operation': LogValue.token('error_response'),
        'provider': LogValue.token('openrouter'),
        'statusCode': LogValue.number(statusCode ?? 0),
        'errorCode': LogValue.errorCode(diagnosticError.errorCode),
      },
      error: diagnosticError,
    );
    if (denied != null) return denied;

    switch (detectedCode) {
      case ApiErrorCode.freeTierExhausted:
      case ApiErrorCode.freeTierBusy:
      case ApiErrorCode.freeTierClientLimit:
      case ApiErrorCode.freeTierNamingLimit:
      case ApiErrorCode.freeTierAttachmentLimit:
      case ApiErrorCode.freeTierBadRequest:
      case ApiErrorCode.freeTierUnavailable:
        return OpenRouterException(
          safeMessage,
          code: detectedCode,
          rejectionReason: rejectionReason,
          reasonDetail: reasonDetail,
          rawMessage: safeMessage,
          statusCode: statusCode,
          retryAfter: retryAfter,
        );
    }

    switch (statusCode) {
      case 401:
      case 403:
        return OpenRouterException(
          'Invalid API key',
          code: ApiErrorCode.authError,
          isFreeTierAuthFailure: freeTier,
          credentialRejected: credentialRejected,
          rawMessage: safeMessage,
          statusCode: statusCode,
          retryAfter: retryAfter,
          rejectedBeforeOutput: rejectedBeforeOutput,
        );
      case 402:
        return OpenRouterException(
          'Insufficient credits',
          code: ApiErrorCode.paymentRequired,
          rawMessage: safeMessage,
          statusCode: statusCode,
          retryAfter: retryAfter,
          rejectedBeforeOutput: rejectedBeforeOutput,
        );
      case 429:
        return OpenRouterException(
          'Rate limit exceeded',
          code: ApiErrorCode.rateLimit,
          rawMessage: safeMessage,
          statusCode: statusCode,
          retryAfter: retryAfter,
          rejectedBeforeOutput: rejectedBeforeOutput,
        );
      case 503:
        return OpenRouterException(
          'Service unavailable',
          code: ApiErrorCode.serviceUnavailable,
          rawMessage: safeMessage,
          statusCode: statusCode,
          retryAfter: retryAfter,
          rejectedBeforeOutput: rejectedBeforeOutput,
        );
      default:
        return OpenRouterException(
          safeMessage,
          code: detectedCode,
          // A 400/404 carrying an explicit key code is classified as auth.
          credentialRejected:
              credentialRejected && detectedCode == ApiErrorCode.authError,
          rejectionReason: rejectionReason,
          reasonDetail: reasonDetail,
          rawMessage: safeMessage,
          statusCode: statusCode,
          retryAfter: retryAfter,
          rejectedBeforeOutput: rejectedBeforeOutput,
        );
    }
  }

  if (e.type == DioExceptionType.connectionTimeout) {
    final timeoutError = OpenRouterException(
      'Connection timeout',
      code: ApiErrorCode.timeout,
    );
    logger.event(
      LogEvents.apiHttpRequestTimedOut,
      fields: {
        'provider': LogValue.token('openrouter'),
        'phase': LogValue.token('connection'),
        'dioType': LogValue.name(e.type),
        'errorCode': LogValue.errorCode(timeoutError.errorCode),
      },
      error: timeoutError,
    );
    return OpenRouterException(
      'Connection timeout',
      code: ApiErrorCode.timeout,
    );
  }
  if (e.type == DioExceptionType.receiveTimeout) {
    final timeoutError = OpenRouterException(
      'Response timeout',
      code: ApiErrorCode.timeout,
    );
    logger.event(
      LogEvents.apiHttpRequestTimedOut,
      fields: {
        'provider': LogValue.token('openrouter'),
        'phase': LogValue.token('receive'),
        'dioType': LogValue.name(e.type),
        'errorCode': LogValue.errorCode(timeoutError.errorCode),
      },
      error: timeoutError,
    );
    return OpenRouterException('Response timeout', code: ApiErrorCode.timeout);
  }

  final networkError = OpenRouterException(
    'Network error',
    code: ApiErrorCode.networkError,
  );
  logger.event(
    e.type == DioExceptionType.cancel
        ? LogEvents.apiHttpRequestCancelled
        : LogEvents.apiProviderDegraded,
    fields: {
      if (e.type != DioExceptionType.cancel)
        'operation': LogValue.token('http_request'),
      'provider': LogValue.token('openrouter'),
      'dioType': LogValue.name(e.type),
      'errorCode': LogValue.errorCode(networkError.errorCode),
    },
    error: networkError,
  );
  return OpenRouterException(
    'Network error: ${e.message}',
    code: ApiErrorCode.networkError,
  );
}

/// Checks the reviewed key-refusal discriminator without exposing the body to
/// the reporting caller.
Future<bool> isOpenRouterStreamKeyRejection(int? status, Object? body) async {
  final data = body is ResponseBody
      ? (await _readResponseBody(body)).text
      : body;
  return isProviderKeyRejection(status, data);
}

/// Billing proof requires a complete, strictly valid UTF-8 body. Diagnostics
/// still use the replacement-decoded text when the input is malformed.
Future<({String text, bool completeUtf8})> _readResponseBody(
  ResponseBody body,
) async {
  const maxBytes = 64 * 1024;
  final bytes = <int>[];
  var truncated = false;
  var failed = false;
  try {
    await for (final chunk in body.stream) {
      final remaining = maxBytes - bytes.length;
      if (remaining <= 0) {
        truncated = true;
        break;
      }
      if (chunk.length <= remaining) {
        bytes.addAll(chunk);
      } else {
        bytes.addAll(chunk.take(remaining));
        truncated = true;
        break;
      }
    }
  } catch (e) {
    failed = true;
    AppLogger.instance.event(
      LogEvents.apiErrorBodyReadTrace,
      fields: {'provider': LogValue.token('openrouter')},
      error: e,
    );
  }
  var completeUtf8 = !failed && !truncated;
  String bodyText;
  try {
    bodyText = utf8.decode(bytes, allowMalformed: !completeUtf8);
    // log-hygiene: ignore HTTP error callers report the response using replacement-decoded text.
  } on FormatException {
    completeUtf8 = false;
    bodyText = utf8.decode(bytes, allowMalformed: true);
  }
  final text = bodyText.isEmpty
      ? '<empty>'
      : truncated
      ? '$bodyText...[truncated]'
      : bodyText;
  return (text: text, completeUtf8: completeUtf8);
}

Object? _tryDecodeJson(Object? data) {
  if (data is String) {
    final trimmed = data.trimLeft();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        return jsonDecode(data);
      } catch (_) {
        return data;
      }
    }
  }
  return data;
}

/// Preserves the original refusal after application-owned catalog recovery.
extension OpenRouterModelRecovery<T> on Future<T> {
  /// Notifies recovery once without replaying this request or replacing its id.
  Future<T> recoverModelRefusal(
    String modelId,
    Future<void> Function(String)? recover,
  ) => onError<OpenRouterException>((error, stack) async {
    if (error.isModelUnavailable) await recover?.call(modelId);
    Error.throwWithStackTrace(error, stack);
  });
}
