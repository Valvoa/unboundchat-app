// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../api/gemini_service.dart';
import '../../../api/openai_service.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../../../api/streaming_chunk.dart';
import '../../../api/self_hosted_service.dart';
import '../../trace/agent_tool_fault.dart';
import '../../trace/agent_trace.dart';
import 'model_attempt_stream.dart';

/// Retains billing refusals across provider adapters and runtime wrappers.
/// Hosted free-tier exhaustion is our quota, even when it also uses HTTP 402.
String? modelFailureErrorCode(Object error) {
  final code = error is LoggableError ? error.errorCode : null;
  if (code == AppErrorCode.providerFreeTierExhausted ||
      code == AppErrorCode.providerPaymentRequired) {
    return code;
  }
  if (error is DioException && error.error != null) {
    final nested = modelFailureErrorCode(error.error!);
    if (nested == AppErrorCode.providerFreeTierExhausted ||
        nested == AppErrorCode.providerPaymentRequired) {
      return nested;
    }
  }
  final status = switch (error) {
    OpenRouterException(:final statusCode) => statusCode,
    OpenAIException(:final statusCode) => statusCode,
    SelfHostedException(:final statusCode) => statusCode,
    GeminiException(:final statusCode) => statusCode,
    DioException(:final response) => response?.statusCode,
    _ => null,
  };
  return status == 402 ? AppErrorCode.providerPaymentRequired : code;
}

/// Stable provider fault classification shared by trace and retry admission.
String modelFaultCode(Object error) {
  if (error is ModelStalledException) return AgentFaultCode.modelStalled;
  if (error is ModelAttemptCancelled) return AgentFaultCode.cancelled;
  int? status;
  String? code;
  var detailText = "";
  if (error is OpenRouterException) {
    status = error.statusCode;
    code = error.code;
    detailText = error.rawMessage ?? error.message;
  } else if (error is OpenAIException) {
    status = error.statusCode;
    code = error.providerCode ?? error.code;
    detailText = error.message;
  } else if (error is SelfHostedException) {
    status = error.statusCode;
    code = error.providerCode ?? error.code;
    detailText = error.message;
  } else if (error is GeminiException) {
    status = error.statusCode;
    code = error.code;
    detailText = error.message;
  } else if (error is DioException) {
    if (CancelToken.isCancel(error)) return AgentFaultCode.cancelled;
    if (error.error != null) {
      final nested = modelFaultCode(error.error!);
      if (nested != AgentFaultCode.modelProviderError) return nested;
    }
    status = error.response?.statusCode;
    final data = error.response?.data;
    if (data is Map) {
      final detail = data['error'];
      if (detail is Map) {
        code = detail['code']?.toString();
        detailText = detail['message'] as String? ?? '';
      } else if (detail is String) {
        detailText = detail;
      }
    } else if (data is String) {
      detailText = data;
    }
    if (status == null) {
      return switch (error.type) {
        DioExceptionType.cancel => AgentFaultCode.cancelled,
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => AgentFaultCode.timeout,
        DioExceptionType.badCertificate => AgentFaultCode.tlsFailed,
        DioExceptionType.connectionError => AgentFaultCode.networkUnreachable,
        _ => AgentFaultCode.modelProviderError,
      };
    }
  }
  final detail = detailText.length <= 4096
      ? detailText.toLowerCase()
      : detailText.substring(0, 4096).toLowerCase();
  if (detail.contains('insufficient_quota') ||
      detail.contains('quota exhausted') ||
      detail.contains('exceeded your current quota') ||
      detail.contains('insufficient credits')) {
    return AgentFaultCode.quotaExhausted;
  }
  if (detail.contains('context_length_exceeded') ||
      detail.contains('maximum context') ||
      detail.contains('context window')) {
    return AgentFaultCode.modelContextOverflow;
  }
  if (code == ApiErrorCode.contextLength) {
    return AgentFaultCode.modelContextOverflow;
  }
  if (code == ApiErrorCode.paymentRequired ||
      code == ApiErrorCode.freeTierExhausted ||
      code == 'insufficient_quota' ||
      code == 'quota_exhausted' ||
      status == 402) {
    return AgentFaultCode.quotaExhausted;
  }
  if (status != null) {
    return switch (status) {
      400 => AgentFaultCode.http400,
      401 => AgentFaultCode.http401,
      403 => AgentFaultCode.http403,
      404 => AgentFaultCode.http404,
      429 => AgentFaultCode.http429,
      >= 500 => AgentFaultCode.http5xx,
      >= 400 => AgentFaultCode.http4xx,
      _ => AgentFaultCode.modelProviderError,
    };
  }
  if (code == 'rate_limit_exceeded' || code == ApiErrorCode.rateLimit) {
    return AgentFaultCode.rateLimited;
  }
  if (error is LoggableError) {
    final mapped = switch (error.errorCode) {
      AppErrorCode.providerContextLengthExceeded =>
        AgentFaultCode.modelContextOverflow,
      AppErrorCode.providerPaymentRequired ||
      AppErrorCode.providerFreeTierExhausted => AgentFaultCode.quotaExhausted,
      AppErrorCode.providerRateLimited ||
      AppErrorCode.providerFreeTierBusy => AgentFaultCode.rateLimited,
      AppErrorCode.providerTimeout => AgentFaultCode.timeout,
      AppErrorCode.providerNetworkError => AgentFaultCode.networkUnreachable,
      _ => null,
    };
    if (mapped != null) return mapped;
  }
  if (error is TimeoutException) return AgentFaultCode.timeout;
  if (error is SocketException) return AgentFaultCode.networkUnreachable;
  if (error is HandshakeException) return AgentFaultCode.tlsFailed;
  return AgentFaultCode.modelProviderError;
}

/// Retains timeout identity across direct and wrapped provider errors.
bool isModelAttemptTimeout(Object error) {
  if (error is TimeoutException) return true;
  if (error is OpenAIException) {
    return error.code == 'timeout' ||
        error.statusCode == 408 ||
        error.statusCode == 504;
  }
  if (error is OpenRouterException) {
    return error.code == ApiErrorCode.timeout ||
        error.statusCode == 408 ||
        error.statusCode == 504;
  }
  if (error is GeminiException) {
    return error.code == 'timeout' ||
        error.statusCode == 408 ||
        error.statusCode == 504;
  }
  if (error is SelfHostedException) {
    return error.code == 'timeout' ||
        error.statusCode == 408 ||
        error.statusCode == 504;
  }
  if (error is DioException) {
    return error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.sendTimeout ||
        error.response?.statusCode == 408 ||
        error.response?.statusCode == 504 ||
        (error.error != null && isModelAttemptTimeout(error.error!));
  }
  return error is LoggableError &&
      error.errorCode == AppErrorCode.providerTimeout;
}

/// A bounded, traced single dispatch for auxiliary calls such as compaction.
/// Provider retries are disabled here too; the caller can retain its existing
/// fallback summary instead of silently replaying a summarizer generation.
Stream<StreamingChunk> tracedModelAttemptStream({
  required Stream<StreamingChunk> Function() source,
  required AgentRunTrace trace,
  required String model,
  required String provider,
  required List<ChatMessage> messages,
  required CancelToken cancelToken,
  required Future<void> cancelled,
  String purpose = 'agent',
}) async* {
  final capture = ModelAttemptTrace(
    trace: trace,
    model: model,
    attempt: 1,
    now: DateTime.now,
    provider: provider,
    messages: messages,
    toolCount: 0,
    purpose: purpose,
  );
  TokenUsage? usage;
  String? generationId;
  Object? failure;
  try {
    await for (final chunk in modelAttemptStream(
      source,
      cancelToken: cancelToken,
      cancelled: cancelled,
      onProgress: capture.progress,
      onReasoningTokens: (count) => capture.reasoningTokens = count,
    )) {
      capture.observe(chunk);
      usage = chunk.usage ?? usage;
      generationId = chunk.generationId ?? generationId;
      yield chunk;
    }
  } catch (error) {
    failure = error;
    rethrow;
  } finally {
    capture.finish(
      usage: usage,
      generationId: generationId,
      error: failure,
      timedOut: failure != null && isModelAttemptTimeout(failure),
      cancelled: failure is ModelAttemptCancelled,
    );
  }
}

/// One request/result pair. Error text is a bounded neutral description, so a
/// provider cannot copy a prompt, credential or tool arguments into the trace.
class ModelAttemptTrace {
  ModelAttemptTrace({
    required this.trace,
    required this.model,
    required this.attempt,
    required this.now,
    required this.provider,
    required List<ChatMessage> messages,
    required this.toolCount,
    String purpose = 'agent',
  }) : started = now() {
    trace.record(
      AgentTraceKind.modelRequest,
      name: model,
      attempt: attempt,
      data: {
        'provider': provider,
        'model': model,
        'purpose': purpose,
        'messageCount': messages.length,
        'approxInputChars': messages.fold<int>(
          0,
          (sum, m) =>
              sum +
              m.content.length +
              (m.toolCalls?.toString().length ?? 0) +
              (m.providerReplay?.toString().length ?? 0),
        ),
        'imageCount': messages.fold<int>(0, (sum, m) => sum + m.images.length),
        'toolCount': toolCount,
        'attempt': attempt,
      },
    );
  }

  final AgentRunTrace trace;
  final String model;
  final String provider;
  final int attempt;
  final int toolCount;
  final DateTime Function() now;
  final DateTime started;
  int? _firstTokenMs;
  bool _finished = false;
  String? finishReason;

  /// Provider-reported reasoning usage; null means unknown.
  int? reasoningTokens;

  /// Marks the first useful delta, including provider-side tool arguments.
  void progress() {
    _firstTokenMs ??= now().difference(started).inMilliseconds;
  }

  /// Reasoning and partial tools are useful output too.
  void observe(StreamingChunk chunk) {
    if (chunk.hasContent ||
        chunk.toolCallStarted != null ||
        chunk.hasToolCalls) {
      progress();
    }
    finishReason = chunk.finishReason ?? finishReason;
  }

  /// Emits exactly one result, even if later usage settlement fails.
  ///
  /// A [cancelled] attempt always keeps [AgentTraceStatus.cancelled], so it is
  /// never forwarded as a model fault; [cancelledFault] only says why it was
  /// cut, such as the work time limit instead of a Stop.
  void finish({
    TokenUsage? usage,
    String? generationId,
    Object? error,
    bool timedOut = false,
    bool cancelled = false,
    String cancelledFault = AgentFaultCode.cancelled,
  }) {
    if (_finished) return;
    _finished = true;
    final fault = error == null
        ? null
        : cancelled
        ? cancelledFault
        : modelFaultCode(error);
    final status = cancelled
        ? AgentTraceStatus.cancelled
        : timedOut
        ? AgentTraceStatus.timeout
        : error == null
        ? AgentTraceStatus.ok
        : AgentTraceStatus.error;
    final elapsed = now().difference(started).inMilliseconds;
    trace.record(
      AgentTraceKind.modelResult,
      name: model,
      attempt: attempt,
      status: status,
      durationMs: elapsed,
      faultCode: fault,
      errorMessage: fault == null ? null : 'Model attempt ended: $fault.',
      errorOrigin: fault == null ? null : 'model_call_runner.stream',
      data: {
        'provider': provider.toLowerCase(),
        'model': model,
        'status': status.name,
        'toolCount': toolCount,
        'finishReason': finishReason,
        'inputTokens': usage?.promptTokens,
        'outputTokens': usage?.completionTokens,
        'cachedTokens': usage?.cachedTokens,
        'reasoningTokens': reasoningTokens,
        'cost': usage?.cost,
        'latencyMs': elapsed,
        'firstTokenMs': _firstTokenMs,
        'generationId': generationId,
      },
    );
  }
}
