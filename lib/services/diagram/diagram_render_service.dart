// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/errors/exceptions.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'diagram_cache_service.dart';

enum DiagramRenderFailureType {
  invalidSyntax,
  invalidOutput,
  upstreamRejected,
  transportOutcomeUnknown,
  processingFailure,
}

/// Service for fetching Mermaid SVGs from mermaid.ink.
///
/// Returns the raw SVG string for post-processing by
/// [MermaidSvgProcessor].
class DiagramRenderService {
  final DiagramCacheService _cache;
  final Dio _dio;

  // Consent is session-only and scoped to this identity-bound service. Keep
  // fingerprints rather than retaining private diagram source in memory.
  final Set<String> _consentedSources = {};

  String _sourceHash(String code) =>
      sha256.convert(utf8.encode(code)).toString();

  bool hasConsent(String code) => _consentedSources.contains(_sourceHash(code));

  void grantConsent(String code) {
    _consentedSources.add(_sourceHash(code));
    AppLogger.instance.event(
      LogEvents.uiDiagramRenderTrace,
      fields: {'phase': LogValue.token('consent_granted')},
      releaseVisible: true,
    );
  }

  /// Reads only the local cache; a miss never authorizes an external request.
  Future<String?> getCachedMermaidSvg(String code, {bool isDark = false}) =>
      _cache.get(isDark, code);

  DiagramRenderService({
    required DiagramCacheService cache,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
  }) : _cache = cache,
       _dio = dio ?? httpClientFactory() {
    _dio.options = BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 15),
    );
    ApiLoggingInterceptor.attachTo(_dio);
  }

  /// Fetch Mermaid SVG from mermaid.ink.
  ///
  /// Checks cache first, then fetches from the API.
  /// Returns raw SVG string (not yet processed for
  /// flutter_svg).
  Future<String> fetchMermaidSvg(String code, {bool isDark = false}) async {
    // Check cache first
    final cached = await _cache.get(isDark, code);
    if (cached != null) return cached;

    // Prepend dark theme config if needed
    final themedCode = isDark ? "%%{init: {'theme': 'dark'}}%%\n$code" : code;

    // Base64-encode the Mermaid code
    final encoded = base64Url.encode(utf8.encode(themedCode));
    final url = 'https://mermaid.ink/svg/$encoded';

    AppLogger.instance.event(
      LogEvents.uiDiagramRenderTrace,
      fields: {
        'phase': LogValue.token('fetch'),
        'charCount': LogValue.count(code.length),
        'dark': LogValue.flag(isDark),
      },
    );

    final cancelToken = CancelToken();
    var byteLimitExceeded = false;
    try {
      final response = await _dio.get<ResponseBody>(
        url,
        cancelToken: cancelToken,
        // Dio subscribes before delivering ResponseBody. Bound that subscription
        // as well as our collector, including data buffered before the await.
        onReceiveProgress: (received, total) {
          if (received > DiagramCacheService.maxSvgBytes) {
            byteLimitExceeded = true;
            cancelToken.cancel('diagram_response_byte_limit');
          }
        },
        options: Options(
          responseType: ResponseType.stream,
          headers: {'Accept': 'image/svg+xml'},
        ),
      );

      final body = response.data;
      if (body == null) {
        throw DiagramRenderException(
          'Empty diagram response',
          type: DiagramRenderFailureType.invalidOutput,
        );
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in body.stream) {
        if (bytes.length + chunk.length > DiagramCacheService.maxSvgBytes) {
          cancelToken.cancel('diagram_response_byte_limit');
          throw DiagramRenderException(
            'Diagram response exceeds byte limit',
            type: DiagramRenderFailureType.invalidOutput,
          );
        }
        bytes.add(chunk);
      }
      String svg;
      try {
        svg = utf8.decode(bytes.takeBytes());
        DiagramCacheService.parseSvg(svg);
      } catch (error) {
        // The typed failure is reported below and by the presentation owner.
        throw DiagramRenderException(
          'Invalid Mermaid output',
          type: DiagramRenderFailureType.invalidOutput,
        );
      }

      // Cache the raw SVG
      await _cache.put(isDark, code, svg);

      AppLogger.instance.event(
        LogEvents.uiDiagramRenderTrace,
        fields: {
          'phase': LogValue.token('received'),
          'charCount': LogValue.count(svg.length),
        },
      );

      return svg;
    } on DiagramRenderException catch (error) {
      AppLogger.instance.event(
        LogEvents.uiDiagramProcessingDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(error.errorCode),
        },
      );
      rethrow;
    } on DioException catch (e) {
      if (byteLimitExceeded) {
        final failure = DiagramRenderException(
          'Diagram response exceeds byte limit',
          type: DiagramRenderFailureType.invalidOutput,
        );
        AppLogger.instance.event(
          LogEvents.uiDiagramProcessingDegraded,
          fields: {
            'errorRuntimeType': LogValue.errorType(failure),
            'errorCode': LogValue.errorCode(failure.errorCode),
          },
        );
        throw failure;
      }
      final statusCode = e.response?.statusCode;
      if (statusCode == 400) {
        throw DiagramRenderException(
          'Mermaid rendering request was rejected',
          type: DiagramRenderFailureType.upstreamRejected,
        );
      }
      throw DiagramRenderException(
        'Failed to render diagram: '
        '${e.message ?? "network error"}',
        type: e.type == DioExceptionType.badResponse && statusCode != null
            ? DiagramRenderFailureType.upstreamRejected
            : DiagramRenderFailureType.transportOutcomeUnknown,
      );
    }
  }
}

/// Thrown by [DiagramRenderService] when Mermaid rendering fails.
///
/// The [message] is safe to surface to a user (the upstream code path
/// builds it from parser/runtime errors with diagram content stripped).
class DiagramRenderException with LoggableError implements Exception {
  final String message;
  final DiagramRenderFailureType type;

  DiagramRenderException(this.message, {required this.type});

  @override
  String get errorCode => switch (type) {
    DiagramRenderFailureType.invalidSyntax =>
      AppErrorCode.diagramRenderInvalidSyntax,
    DiagramRenderFailureType.invalidOutput =>
      AppErrorCode.diagramRenderInvalidOutput,
    DiagramRenderFailureType.upstreamRejected =>
      AppErrorCode.diagramRenderUpstreamRejected,
    DiagramRenderFailureType.transportOutcomeUnknown =>
      AppErrorCode.diagramRenderTransportOutcomeUnknown,
    DiagramRenderFailureType.processingFailure =>
      AppErrorCode.diagramRenderProcessingFailure,
  };

  @override
  Map<String, LogValue> get fields => {
    'diagramRenderType': LogValue.name(type),
  };

  @override
  String toString() => 'DiagramRenderException: $message';
}

final diagramRenderServiceProvider = Provider<DiagramRenderService>((ref) {
  final cache = ref.watch(diagramCacheServiceProvider);
  return DiagramRenderService(
    cache: cache,
    httpClientFactory: ref.watch(httpClientFactoryProvider),
  );
});
