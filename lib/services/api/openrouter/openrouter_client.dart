import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../core/config/app_config.dart';
import '../../../core/network/http_client_factory.dart';
import '../../../core/config/backend_build_profile.dart';
import '../../../core/config/supabase_public_key.dart';
import '../../../core/async/bounded.dart';
import '../../../core/constants/api_constants.dart';
import '../../../core/errors/exceptions.dart';
import '../../../features/chat/domain/ai_safety_policy.dart';
import '../../../features/chat/domain/web_search_settings.dart';
import '../../../features/settings/domain/model_routing_settings.dart';
import '../../agent/runtime/contracts/prompt_types.dart';
import '../../analytics/supabase_config.dart';
import '../../debug_control/network_simulator.dart';
import '../../debug_control/session_logger.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../privacy/ai_transfer_client_admission.dart';
import '../../privacy/ai_transfer_consent_scope.dart';
import '../api_logging_interceptor.dart';
import '../openrouter_api_key.dart';
import '../provider_api_key.dart';
import '../streaming_chunk.dart';
import '../model_server_tools.dart';
import '../sse/sse_decoder.dart' show SseProtocolException;
import 'audio_speech.dart';
import 'interactive_model_eligibility.dart';
import 'free_tier_context_budget.dart';
import 'diagnostic_breadcrumb_interceptor.dart';
import 'model_retry_scope.dart';
import 'openrouter_balance.dart';
import 'openrouter_consent_routes.dart';
import 'openrouter_request_builder.dart';
import 'openrouter_response_decoder.dart';
import 'openrouter_errors.dart';
import 'openrouter_models.dart';
import 'sse_parser.dart';

export 'openrouter_balance.dart' show OpenRouterBalance;
export 'openrouter_errors.dart'
    show ApiErrorCode, OpenRouterException, detectErrorCode;

export 'openrouter_models.dart';
part 'agent_model_service.dart';
part 'openrouter_diagnostics.dart';
part 'openrouter_completion_helpers.dart';
part 'openrouter_chat_message.dart';

/// Model information from OpenRouter
class OpenRouterModel {
  final String id;
  final String name;
  final String? description;
  final int? contextLength;
  final double? promptPricing; // per 1M tokens
  final double? completionPricing; // per 1M tokens
  final double? webSearchPricing; // per search operation
  final List<String> capabilities;
  final bool supportsReasoning;
  final bool supportsAudio; // Whether the model accepts audio input
  final bool supportsAudioOutput; // Whether the model produces audio output
  final bool supportsFiles; // Whether the model accepts file/document input
  final bool supportsTools; // Whether the model supports tool/function calling
  final bool hasAvailableProvider; // Whether the model can actually be used
  final bool
  supportsZdr; // Zero Data Retention support (set after cross-referencing)

  const OpenRouterModel({
    required this.id,
    required this.name,
    this.description,
    this.contextLength,
    this.promptPricing,
    this.completionPricing,
    this.webSearchPricing,
    this.capabilities = const [],
    this.supportsReasoning = false,
    this.supportsAudio = false,
    this.supportsAudioOutput = false,
    this.supportsFiles = false,
    this.supportsTools = false,
    this.hasAvailableProvider = true,
    this.supportsZdr = false,
  });

  /// Create a copy with ZDR support flag set
  OpenRouterModel copyWithZdr(bool supportsZdr) {
    return OpenRouterModel(
      id: id,
      name: name,
      description: description,
      contextLength: contextLength,
      promptPricing: promptPricing,
      completionPricing: completionPricing,
      webSearchPricing: webSearchPricing,
      capabilities: capabilities,
      supportsReasoning: supportsReasoning,
      supportsAudio: supportsAudio,
      supportsAudioOutput: supportsAudioOutput,
      supportsFiles: supportsFiles,
      supportsTools: supportsTools,
      hasAvailableProvider: hasAvailableProvider,
      supportsZdr: supportsZdr,
    );
  }

  factory OpenRouterModel.fromJson(Map<String, dynamic> json) {
    final pricing = json['pricing'] as Map<String, dynamic>?;
    final modelId = json['id'] as String;

    // Check if model has an available provider
    // top_provider being null means no provider is available for this model
    final topProvider = json['top_provider'];
    final hasAvailableProvider = topProvider != null;

    // Parse capabilities from architecture or top_provider
    final capabilities = <String>[];
    final architecture = json['architecture'] as Map<String, dynamic>?;
    final modality = architecture?['modality'] as String?;
    final inputModalities = architecture?['input_modalities'] as List<dynamic>?;
    // Vision = image INPUT: only the left side of `in->out` counts.
    final imageInput =
        inputModalities?.contains('image') ??
        (modality?.split('->').first.contains('image') ?? false);
    if (imageInput) capabilities.add('vision');
    if (modality?.contains('text') ?? false) capabilities.add('text');

    // Check for audio and file support from input_modalities
    final supportsAudio = inputModalities?.contains('audio') ?? false;
    final supportsFiles = inputModalities?.contains('file') ?? false;

    // Check for audio output from output_modalities
    final outputModalities =
        architecture?['output_modalities'] as List<dynamic>?;
    final supportsAudioOutput = outputModalities?.contains('audio') ?? false;

    // Image output: OpenRouter's documented signal is `output_modalities`
    // (then the output side of `in->out`); ID patterns only cover catalog
    // entries that publish neither. `google/gemini-3.1-flash-image` (Nano
    // Banana 2) matches no pattern, so it was sent as a text model.
    // OpenRouter's own routers (`openrouter/auto`) declare image output only
    // because some routed model can produce it; they stay general chat models.
    final isRouter = modelId.startsWith('openrouter/');
    final imageOutput =
        !isRouter &&
        (outputModalities?.contains('image') ??
            (modality?.contains('->') ?? false
                ? modality!.split('->').last.contains('image')
                : _isImageGenerationModel(modelId)));
    if (imageOutput) {
      capabilities.add('image_generation');
    }

    // Check for reasoning and tools support from supported_parameters
    final supportedParams = json['supported_parameters'] as List<dynamic>?;
    final supportsReasoning = supportedParams?.contains('reasoning') ?? false;
    final supportsTools = supportedParams?.contains('tools') ?? false;

    return OpenRouterModel(
      id: modelId,
      name: _resolveModelName(json['name'] as String?, modelId),
      description: json['description'] as String?,
      contextLength: json['context_length'] as int?,
      promptPricing: _parsePrice(pricing?['prompt']),
      completionPricing: _parsePrice(pricing?['completion']),
      webSearchPricing: _parsePrice(pricing?['web_search']),
      capabilities: capabilities,
      supportsReasoning: supportsReasoning,
      supportsAudio: supportsAudio,
      supportsAudioOutput: supportsAudioOutput,
      supportsFiles: supportsFiles,
      supportsTools: supportsTools,
      hasAvailableProvider: hasAvailableProvider,
    );
  }

  static bool _isImageGenerationModel(String modelId) {
    final imageGenPatterns = [
      'flux',
      'dall-e',
      'stable-diffusion',
      'sdxl',
      'playground',
      'midjourney',
      'ideogram',
      // Gemini image generation models (Nano Banana variants)
      'gemini-2.5-flash-image',
      'gemini-3-pro-image',
      'nano-banana',
      '-image-preview',
    ];
    final lowerModelId = modelId.toLowerCase();
    return imageGenPatterns.any((pattern) => lowerModelId.contains(pattern));
  }

  static double? _parsePrice(dynamic price) {
    if (price == null) return null;
    if (price is num) return price.toDouble();
    if (price is String) return double.tryParse(price);
    return null;
  }

  /// Returns [apiName] if non-null and non-empty, otherwise a
  /// human-readable form of [modelId].
  static String _resolveModelName(String? apiName, String modelId) {
    if (apiName != null && apiName.trim().isNotEmpty) return apiName;
    AppLogger.instance.event(
      LogEvents.apiModelNameResolveTrace,
      fields: _openRouterFields(modelId: modelId, phase: 'humanized_fallback'),
    );
    return _humanizeModelId(modelId);
  }

  /// Converts `"google/gemini-3.1-pro"` → `"Gemini 3.1 Pro"`.
  static String _humanizeModelId(String modelId) {
    // Strip provider prefix (e.g. "google/")
    final afterSlash = modelId.contains('/')
        ? modelId.split('/').last
        : modelId;
    // Strip known suffixes like :free, :extended, :nitro
    final base = afterSlash.split(':').first;
    // Split on hyphens/underscores, capitalise each word
    return base
        .split(RegExp(r'[-_]'))
        .map((w) => w.isEmpty ? '' : '${w[0].toUpperCase()}${w.substring(1)}')
        .join(' ');
  }

  bool get supportsVision => capabilities.contains('vision');
  bool get supportsImageGeneration => capabilities.contains('image_generation');
}

/// HTTP client for OpenRouter's chat-completion API.
///
/// The default chat backend for UnboundChat — one API key gives access
/// to 300+ models from many providers. Covers chat completions
/// (streaming + non-streaming), model listing, ZDR-aware filtering,
/// per-generation cost lookup, and balance/credit queries.
///
/// Decomposed into focused modules in `lib/services/api/openrouter/`:
/// [OpenRouterRequestBuilder] composes payloads, [SseParser] parses the
/// stream, [OpenRouterResponseDecoder] turns chunks into
/// [StreamingChunk]s, and this class glues them together. See
/// `docs/llms-full.txt` for the underlying API contract.
class OpenRouterService implements AgentModelService {
  /// The application owns catalog recovery; the transport never replays a turn.
  Future<void> Function(String modelId)? onModelUnavailable;

  final Dio _dio;
  final Future<ModelRoutingSettings> Function()? _routingSettingsSource;
  // Waits out the backoff between [streamMessage] attempts.
  final Future<void> Function(Duration) _retryDelay;
  @override
  final AiTransferClientAdmission? consentAdmission;
  late final _consentRoutes = OpenRouterConsentRoutes(_dio);

  Future<AiTransferRoute> resolveTransferRoute(
    Map<String, dynamic> configuration,
  ) => _consentRoutes.resolve(configuration);
  final ProviderApiKey _credential;
  String get _apiKey => _credential.headerValue;

  /// Whether chat completions use the free-tier proxy instead of OpenRouter.
  bool get isFreeTier => _usesFreeTier;
  final bool _usesFreeTier;

  OpenRouterService({
    required String apiKey,
    bool storedCredential = false,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    this.consentAdmission,
    Future<ModelRoutingSettings> Function()? routingSettingsSource,
    // Tests replace the real backoff so retry paths never wait on the clock.
    Future<void> Function(Duration)? retryDelay,
  }) : _usesFreeTier = false,
       _routingSettingsSource = routingSettingsSource,
       _credential = loadOpenRouterApiKey(
         apiKey,
         storedCredential: storedCredential,
       ),
       _dio = dio ?? httpClientFactory(),
       _retryDelay = retryDelay ?? Future<void>.delayed {
    _dio.options = BaseOptions(
      baseUrl: ApiConstants.openRouterBaseUrl,
      connectTimeout: ApiConstants.connectionTimeout,
      receiveTimeout: ApiConstants.receiveTimeout,
      headers: {
        'Authorization': 'Bearer $_apiKey',
        'Content-Type': 'application/json',
        if (BackendBuildProfile.selected.openRouterReferer.isNotEmpty)
          'HTTP-Referer': BackendBuildProfile.selected.openRouterReferer,
        'X-Title': 'UnboundChat',
      },
    );

    _attachRoutingPreferences();
    _dio.interceptors.add(
      AiTransferAdmissionInterceptor(
        admission: consentAdmission,
        resolveRoute: resolveTransferRoute,
      ),
    );

    _dio.httpClientAdapter = AiTransferAdmissionAdapter(_dio.httpClientAdapter);
    ApiLoggingInterceptor.attachTo(_dio);
    // Sentry keeps a content-free lifecycle breadcrumb; the shared
    // interceptor above owns method/host/status/elapsed failure metadata.
    _dio.interceptors.add(DiagnosticBreadcrumbInterceptor());

    // Agent-test recording and simulation are inactive outside agent_test mode.
    SessionLogger.attachIfActive(_dio);
    NetworkSimulator.attachIfActive(_dio);
  }

  /// Creates the same chat API through the free-tier Supabase proxy.
  factory OpenRouterService.freeTier({
    required String deviceId,
    String? admissionToken,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    Future<ModelRoutingSettings> Function()? routingSettingsSource,
  }) {
    if (!AppConfig.kServerFreeTierEnabled) {
      throw OpenRouterException(
        'Free tier is unavailable.',
        code: ApiErrorCode.freeTierUnavailable,
      );
    }
    return OpenRouterService._freeTier(
      deviceId: deviceId,
      admissionToken: admissionToken,
      dio: dio,
      httpClientFactory: httpClientFactory,
      routingSettingsSource: routingSettingsSource,
    );
  }

  OpenRouterService._freeTier({
    required String deviceId,
    String? admissionToken,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    Future<ModelRoutingSettings> Function()? routingSettingsSource,
  }) : _usesFreeTier = true,
       _routingSettingsSource = routingSettingsSource,
       consentAdmission = null,
       _credential = const ProviderApiKey.absent(),
       _dio = dio ?? httpClientFactory(),
       _retryDelay = Future<void>.delayed {
    _dio.options = BaseOptions(
      baseUrl: ApiConstants.freeTierProxyBaseUrl,
      connectTimeout: ApiConstants.connectionTimeout,
      receiveTimeout: ApiConstants.receiveTimeout,
      headers: {
        ...SupabasePublicKey(SupabaseConfig.supabaseAnonKey).headers(),
        'Content-Type': 'application/json',
        'X-Device-Id': deviceId,
        'X-Free-Tier-Admission': ?admissionToken,
      },
    );

    _attachRoutingPreferences();
    _dio.interceptors.add(
      AiTransferAdmissionInterceptor(
        admission: consentAdmission,
        resolveRoute: resolveTransferRoute,
      ),
    );

    _dio.httpClientAdapter = AiTransferAdmissionAdapter(_dio.httpClientAdapter);
    ApiLoggingInterceptor.attachTo(_dio);
    _dio.interceptors.add(DiagnosticBreadcrumbInterceptor());
    SessionLogger.attachIfActive(_dio);
  }

  // All completion paths (chat, tools, helpers, JSON and speech) share this
  // transport boundary. Preferences precede consent route resolution.
  void _attachRoutingPreferences() {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          if (options.method != 'POST' ||
              !options.path.endsWith('/chat/completions')) {
            handler.next(options);
            return;
          }
          try {
            final encoded = options.data is String;
            final body = encoded
                ? jsonDecode(options.data as String)
                : options.data;
            if (rejectNonInteractiveOpenRouterModel(body, options, handler)) {
              return;
            }
            final settings =
                await (_routingSettingsSource?.call() ??
                    Future.value(const ModelRoutingSettings()));
            if (body is Map<String, dynamic>) {
              final routed = settings.applyTo(body, proxy: isFreeTier);
              options.data = encoded ? jsonEncode(routed) : routed;
            }
            handler.next(options);
            // log-hygiene: ignore Dio callers report rejection in _handleError or requestSpeech.
          } catch (error, stack) {
            handler.reject(
              DioException(
                requestOptions: options,
                error: StateError('Model routing preferences unavailable'),
                stackTrace: stack,
              ),
            );
          }
        },
      ),
    );
  }

  /// Fetch available models
  /// Only returns models that have active providers (can actually be used)
  Future<List<OpenRouterModel>> getModels() async {
    _credential.requireValid();
    try {
      final response = await _dio.get(ApiConstants.openRouterModelsEndpoint);
      final data = response.data['data'] as List;
      final allModels = data
          .map((json) => OpenRouterModel.fromJson(json as Map<String, dynamic>))
          .toList();

      // Filter out models without available providers
      final availableModels = allModels
          .where(
            (model) =>
                model.hasAvailableProvider &&
                isInteractiveOpenRouterModel(model.id),
          )
          .toList();

      AppLogger.instance.event(
        LogEvents.apiModelCatalogOk,
        fields: _openRouterFields(
          extra: {
            'modelCount': LogValue.count(allModels.length),
            'availableCount': LogValue.count(availableModels.length),
          },
        ),
      );

      return availableModels;
    } on DioException catch (e) {
      throw _handleError(e);
    }
  }

  /// Fetch model IDs that support Zero Data Retention
  /// Returns a set of model IDs for fast lookup
  Future<Set<String>> getZdrModelIds() async {
    _credential.requireValid();
    if (isFreeTier) {
      AppLogger.instance.event(
        LogEvents.apiZdrCatalogTrace,
        fields: _openRouterFields(phase: 'free_tier_skipped'),
      );
      return {};
    }

    try {
      AppLogger.instance.event(
        LogEvents.apiZdrCatalogTrace,
        fields: _openRouterFields(phase: 'fetching'),
      );

      final response = await _dio.get(ApiConstants.openRouterZdrEndpoint);

      // The ZDR endpoint returns { "data": [...] } with model objects
      // Each object has 'name' field in format: "Provider | model/id"
      final responseData = response.data;
      List<dynamic> data;

      if (responseData is Map<String, dynamic>) {
        // Handle wrapped response: { "data": [...] }
        data = responseData['data'] as List<dynamic>? ?? [];
        AppLogger.instance.event(
          LogEvents.apiZdrCatalogDecodeTrace,
          fields: _openRouterFields(
            extra: {
              'responseShape': LogValue.token('map'),
              'itemCount': LogValue.count(data.length),
            },
          ),
        );
      } else if (responseData is List) {
        // Handle direct array response
        data = responseData;
        AppLogger.instance.event(
          LogEvents.apiZdrCatalogDecodeTrace,
          fields: _openRouterFields(
            extra: {
              'responseShape': LogValue.token('list'),
              'itemCount': LogValue.count(data.length),
            },
          ),
        );
      } else {
        AppLogger.instance.event(
          LogEvents.apiProviderDegraded,
          fields: _openRouterFields(
            operation: 'zdr_catalog_decode',
            extra: {'responseType': LogValue.errorType(responseData)},
          ),
        );
        return {};
      }

      final zdrModelIds = <String>{};

      for (final item in data) {
        if (item is Map<String, dynamic>) {
          // Try 'id' field first (standard model ID)
          final id = item['id'] as String?;
          if (id != null && id.isNotEmpty) {
            zdrModelIds.add(id);
            continue;
          }

          // Fallback: The 'name' field contains "Provider | model/id"
          // Extract model ID after the pipe: "Groq | qwen/qwen3-32b" -> "qwen/qwen3-32b"
          final name = item['name'] as String?;
          if (name != null && name.contains('|')) {
            final modelId = name.split('|').last.trim();
            zdrModelIds.add(modelId);
          } else if (name != null) {
            // If no pipe, use name directly as it might be the model ID
            zdrModelIds.add(name);
          }
        }
      }

      AppLogger.instance.event(
        LogEvents.apiZdrCatalogOk,
        fields: _openRouterFields(
          extra: {'modelCount': LogValue.count(zdrModelIds.length)},
        ),
      );

      return zdrModelIds;
    } on DioException catch (e) {
      final isTimeout =
          e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout;
      final event = switch (e.type) {
        DioExceptionType.cancel => LogEvents.apiZdrCatalogCancelled,
        _ when isTimeout => LogEvents.apiZdrCatalogTimedOut,
        _ => LogEvents.apiProviderFailed,
      };
      AppLogger.instance.event(
        event,
        fields: _openRouterFields(
          operation: event == LogEvents.apiProviderFailed
              ? 'zdr_catalog'
              : null,
          dioType: e.type,
          statusCode: e.response?.statusCode,
          extra: failureReasonFields(
            e,
            fallbackCode: AppErrorCode.providerApiError,
          ),
        ),
        error: e,
        stackTrace: e.stackTrace,
      );
      // Return empty set on error - will show all models but without ZDR badges
      return {};
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.apiProviderFailed,
        fields: _openRouterFields(
          operation: 'zdr_catalog_decode',
          errorCode: AppErrorCode.apiUnclassified,
        ),
        error: e,
        stackTrace: stackTrace,
      );
      return {};
    }
  }

  /// Fetch models with ZDR support information
  /// Cross-references with ZDR endpoint to mark which models support Zero Data Retention
  Future<List<OpenRouterModel>> getModelsWithZdrInfo() async {
    _credential.requireValid();
    // Fetch both lists in parallel
    final results = await Future.wait([getModels(), getZdrModelIds()]);

    final models = results[0] as List<OpenRouterModel>;
    final zdrModelIds = results[1] as Set<String>;

    // Mark models that support ZDR
    final modelsWithZdr = models.map((model) {
      final supportsZdr = zdrModelIds.contains(model.id);
      return model.copyWithZdr(supportsZdr);
    }).toList();

    final zdrCount = modelsWithZdr.where((m) => m.supportsZdr).length;
    AppLogger.instance.event(
      LogEvents.apiModelCatalogEnrichOk,
      fields: _openRouterFields(
        extra: {
          'modelCount': LogValue.count(modelsWithZdr.length),
          'zdrCount': LogValue.count(zdrCount),
        },
      ),
    );

    return modelsWithZdr;
  }

  /// Send a chat completion request (non-streaming)
  Future<String> sendMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<ChatMessage> messages,
    double? temperature,
    int? maxTokens,
    bool zdrEnabled = false,
    OpenRouterGenerationCallback? onGeneration,
  }) => _sendMessage(
    transferPurpose: transferPurpose,
    transferOperation: transferOperation,
    requestIsCurrent: requestIsCurrent,
    modelId: modelId,
    messages: messages,
    temperature: temperature,
    maxTokens: maxTokens,
    zdrEnabled: zdrEnabled,
    onGeneration: onGeneration,
  ).recoverModelRefusal(modelId, onModelUnavailable);

  Future<String> _collectFreeTierMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<ChatMessage> messages,
    double? temperature,
    int? maxTokens,
    required bool zdrEnabled,
    OpenRouterGenerationCallback? onGeneration,
  }) async {
    final content = StringBuffer();
    String? generationId;
    TokenUsage? usage;
    var receivedChunk = false;

    await for (final chunk in _streamMessageInternal(
      transferPurpose: transferPurpose,
      transferOperation: transferOperation,
      requestIsCurrent: requestIsCurrent,
      callerLogsFailure: false,
      modelId: modelId,
      messages: messages,
      temperature: temperature,
      maxTokens: maxTokens,
      zdrEnabled: zdrEnabled,
    )) {
      receivedChunk = true;
      final delta = chunk.content;
      if (delta != null) content.write(delta);
      generationId = chunk.generationId ?? generationId;
      usage = chunk.usage ?? usage;
    }

    if (!receivedChunk) {
      throw OpenRouterException('No response from model');
    }
    onGeneration?.call(generationId, usage);
    return content.toString();
  }

  /// Send a simple single-turn message (convenience wrapper for preprocessing)
  /// Useful for short preprocessing tasks like search query optimization.
  Future<String> sendSingleMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    Set<AiTransferData> sourceData = const {},
    required String model,
    required String systemPrompt,
    required String userMessage,
    int? maxTokens,
    bool zdrEnabled = false,
    OpenRouterGenerationCallback? onGeneration,
  }) async {
    final messages = [
      ChatMessage(role: 'system', content: systemPrompt),
      ChatMessage(role: 'user', content: userMessage, sourceData: sourceData),
    ];

    return sendMessage(
      transferPurpose: transferPurpose,
      transferOperation: transferOperation,
      requestIsCurrent: requestIsCurrent,
      modelId: model,
      messages: messages,
      temperature: 0.3, // Low temperature for consistent preprocessing
      maxTokens: maxTokens ?? 100,
      zdrEnabled: zdrEnabled,
      onGeneration: onGeneration,
    );
  }

  /// Send a single-turn message expecting a JSON response.
  ///
  /// Uses `response_format: {type: 'json_object'}` to instruct
  /// the model to return valid JSON. Falls back gracefully if
  /// the response isn't valid JSON.
  Future<Map<String, dynamic>> sendJsonMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String model,
    required String systemPrompt,
    required String userMessage,
    int? maxTokens,
    bool zdrEnabled = false,
  }) => _sendJsonMessage(
    transferPurpose: transferPurpose,
    transferOperation: transferOperation,
    requestIsCurrent: requestIsCurrent,
    model: model,
    systemPrompt: systemPrompt,
    userMessage: userMessage,
    maxTokens: maxTokens,
    zdrEnabled: zdrEnabled,
  ).recoverModelRefusal(model, onModelUnavailable);

  /// Generate speech audio from text using an audio-output model.
  ///
  /// Uses streaming SSE (required by OpenRouter for audio output).
  /// Accumulates base64 audio chunks and returns decoded WAV bytes, or
  /// null if the call fails. Implementation lives in [requestSpeech] in
  /// `audio_speech.dart`; this method is a thin delegator that preserves
  /// the public API.
  Future<Uint8List?> generateSpeech({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String text,
    required String modelId,
    String voice = 'alloy',
    bool zdrEnabled = false,
    void Function(int receivedPcmBytes)? onProgress,
    OpenRouterGenerationCallback? onGeneration,
    void Function()? onRefused,
    CancelToken? cancelToken,
  }) {
    _credential.requireValid();
    return requestSpeech(
      transferPurpose: transferPurpose,
      transferOperation: transferOperation,
      requestIsCurrent: requestIsCurrent,
      dio: _dio,
      text: text,
      modelId: modelId,
      voice: voice,
      zdrEnabled: zdrEnabled,
      onProgress: onProgress,
      onGeneration: onGeneration,
      onRefused: onRefused,
      cancelToken: cancelToken,
    );
  }

  static TokenUsage? _tokenUsageFromResponse(Object? rawUsage) {
    if (rawUsage is! Map) return null;
    final promptTokens = (rawUsage['prompt_tokens'] as num?)?.toInt() ?? 0;
    final completionTokens =
        (rawUsage['completion_tokens'] as num?)?.toInt() ?? 0;
    return TokenUsage(
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      totalTokens:
          (rawUsage['total_tokens'] as num?)?.toInt() ??
          promptTokens + completionTokens,
      cost: (rawUsage['cost'] as num?)?.toDouble(),
    );
  }

  /// Send a streaming chat completion request
  /// Returns StreamingChunk which may contain both content and reasoning
  /// Automatically retries on transient network errors (up to 2 retries)
  ///
  /// When [zdrEnabled] is true, adds provider preferences for Zero Data Retention:
  /// - Enforces ZDR-compliant providers only
  /// - Denies data collection
  ///
  /// When [webSearchEnabled] is true, adds the web search plugin:
  /// - Uses native search for OpenAI, Anthropic, Perplexity, xAI models
  /// - Falls back to Exa search for other models
  /// - Returns citations/annotations in the response
  @override
  Stream<StreamingChunk> streamMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<ChatMessage> messages,
    String? freeTierPurpose,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    // Advanced sampling parameters
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    // Penalty parameters
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    // Other parameters
    int? seed,
    List<String>? stopSequences,
    bool supportsImageGeneration = false,
    bool zdrEnabled = false,
    bool webSearchEnabled = false,
    WebSearchSettings? webSearchSettings,
    List<Map<String, dynamic>>? tools,
    List<ModelServerTool>? serverTools,
    void Function(ModelServerToolActivity)? onServerToolActivity,
    PromptCacheDirectives? promptCache,
    bool captureProviderReplay = false,
    CancelToken? cancelToken,
  }) async* {
    _credential.requireValid();
    const maxRetries = 3;
    const retryDelay = Duration(seconds: 1);

    int attempt = 0;
    bool hasYieldedContent = false;
    // Successful headers mark the paid attempt accepted before any chunk.
    bool requestAccepted = false;
    bool contextRetried = false;
    final refusals = OpenRouterRefusalChain(
      () => requestAccepted || hasYieldedContent,
    );

    if (zdrEnabled) {
      AppLogger.instance.event(
        LogEvents.apiMessageStreamObserved,
        fields: _openRouterFields(
          modelId: modelId,
          extra: {'zdrEnabled': LogValue.flag(true)},
        ),
      );
    }

    // Log web search settings
    final effectiveSearchSettings =
        webSearchSettings ?? const WebSearchSettings();
    if (webSearchEnabled) {
      AppLogger.instance.event(
        LogEvents.apiMessageStreamObserved,
        fields: _openRouterFields(
          modelId: modelId,
          extra: {
            'webSearchEnabled': LogValue.flag(true),
            'searchEngine': LogValue.token(
              effectiveSearchSettings.engineOverride ?? 'auto',
            ),
            'maxResults': LogValue.count(effectiveSearchSettings.maxResults),
            'contextSize': LogValue.token(
              effectiveSearchSettings.searchContextSize,
            ),
          },
        ),
      );
    }

    while (true) {
      attempt++;
      try {
        await for (final chunk in _streamMessageInternal(
          transferPurpose: transferPurpose,
          transferOperation: transferOperation,
          requestIsCurrent: requestIsCurrent,
          onRequestAccepted: () => requestAccepted = true,
          forceFreeTierTrim: contextRetried,
          callerLogsFailure: true,
          modelId: modelId,
          messages: messages,
          freeTierPurpose: freeTierPurpose,
          temperature: temperature,
          maxTokens: maxTokens,
          reasoningEffort: reasoningEffort,
          topP: topP,
          topK: topK,
          minP: minP,
          topA: topA,
          frequencyPenalty: frequencyPenalty,
          presencePenalty: presencePenalty,
          repetitionPenalty: repetitionPenalty,
          seed: seed,
          stopSequences: stopSequences,
          supportsImageGeneration: supportsImageGeneration,
          zdrEnabled: zdrEnabled,
          webSearchEnabled: webSearchEnabled,
          webSearchSettings: effectiveSearchSettings,
          tools: tools,
          serverTools: serverTools,
          onServerToolActivity: onServerToolActivity,
          promptCache: promptCache,
          captureProviderReplay: captureProviderReplay,
          cancelToken: cancelToken,
        ).transform(refusals.attempt())) {
          hasYieldedContent = true;
          yield chunk;
        }
        return; // Stream completed successfully
      } catch (e) {
        // Proxy validation happens before admission, so this repair cannot
        // duplicate an accepted generation, including under caller-owned retries.
        if (isFreeTier &&
            !contextRetried &&
            !requestAccepted &&
            !hasYieldedContent &&
            e is OpenRouterException &&
            e.isFreeTierContextOverflow &&
            e.rejectionReason == 'conversation_size') {
          contextRetried = true;
          AppLogger.instance.event(
            LogEvents.apiProviderDegraded,
            fields: _openRouterFields(
              operation: 'free_tier_context',
              phase: 'context_retry',
            ),
            error: e,
          );
          continue;
        }
        // Missing response headers do not prove that a paid POST was unsent.
        // Retry explicit refusals only; ambiguous transport outcomes surface
        // to the caller without starting another generation.
        final isRetryable = e is OpenRouterException && e.isRetryableRefusal;
        final canRetry =
            !ModelRetryScope.callerOwnsRetries &&
            attempt <= maxRetries &&
            !hasYieldedContent &&
            !requestAccepted &&
            isRetryable;
        final outcomeUnknown =
            e is HttpException ||
            e is DioException ||
            (e is OpenRouterException &&
                const {
                  ApiErrorCode.networkError,
                  ApiErrorCode.timeout,
                  'stream_error',
                }.contains(e.code));
        if (!hasYieldedContent && outcomeUnknown) {
          AppLogger.instance.event(
            LogEvents.apiProviderDegraded,
            fields: _openRouterFields(
              operation: 'message_stream',
              phase: requestAccepted
                  ? 'accepted_outcome_unknown'
                  : 'dispatch_outcome_unknown',
              extra: {
                'attempt': LogValue.count(attempt),
                'retryAllowed': LogValue.flag(false),
              },
            ),
            error: e,
          );
        }

        if (canRetry) {
          // Use longer delay for rate limits to let the window reset
          final isRateLimit =
              e.code == ApiErrorCode.rateLimit ||
              e.code == ApiErrorCode.freeTierBusy;
          final delay = isRateLimit
              ? Duration(seconds: 3 * attempt)
              : retryDelay;
          AppLogger.instance.event(
            LogEvents.apiProviderDegraded,
            fields: _openRouterFields(
              operation: 'message_stream',
              phase: 'retry_scheduled',
              extra: {
                'attempt': LogValue.count(attempt),
                'rateLimited': LogValue.flag(isRateLimit),
                'retryDelayMs': LogValue.elapsed(delay),
              },
            ),
            error: e,
          );
          await _retryDelay(delay);
          continue;
        }

        // The single error record of a failed stream, in every build mode:
        // every attempt, the last included, is marked caller-retried, so the
        // release-only HTTP interceptor logs only a warning. An admission
        // refusal never reached the provider; the interceptor keeps its error.
        if (e is! AiTransferAdmissionException) {
          AppLogger.instance.event(
            e is OpenRouterException && e.code == ApiErrorCode.paymentRequired
                ? LogEvents.apiProviderBlocked
                : e is OpenRouterException && e.code == ApiErrorCode.timeout
                ? LogEvents.apiProviderTimedOut
                : LogEvents.apiProviderFailed,
            fields: _openRouterFields(
              operation: 'message_stream',
              extra: {
                'attempt': LogValue.count(attempt),
                'retryable': LogValue.flag(isRetryable),
                if (e is OpenRouterException && e.isModelUnavailable)
                  ...modelRefusalFields(
                    modelId: modelId,
                    freeTier: isFreeTier,
                    reasonDetail: e.unavailableReasonDetail,
                  ),
              },
            ),
            error: e,
          );
        }
        if (e is OpenRouterException && e.isModelUnavailable) {
          await onModelUnavailable?.call(modelId);
        }
        rethrow;
      }
    }
  }

  /// Internal streaming implementation
  Stream<StreamingChunk> _streamMessageInternal({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,

    /// Response headers prove acceptance; their absence leaves it unknown.
    void Function()? onRequestAccepted,
    bool forceFreeTierTrim = false,

    /// True when the caller ([streamMessage]) logs the terminal failure at
    /// error level, so failures here and in the interceptor are warnings.
    required bool callerLogsFailure,
    required String modelId,
    required List<ChatMessage> messages,
    String? freeTierPurpose,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    // Advanced sampling parameters
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    // Penalty parameters
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    // Other parameters
    int? seed,
    List<String>? stopSequences,
    bool supportsImageGeneration = false,
    bool zdrEnabled = false,
    bool webSearchEnabled = false,
    WebSearchSettings webSearchSettings = const WebSearchSettings(),
    List<Map<String, dynamic>>? tools,
    List<ModelServerTool>? serverTools,
    void Function(ModelServerToolActivity)? onServerToolActivity,
    PromptCacheDirectives? promptCache,
    bool captureProviderReplay = false,
    CancelToken? cancelToken,
  }) async* {
    try {
      final requestData = buildStreamRequest(
        modelId: modelId,
        messages: messages,
        temperature: temperature,
        maxTokens: maxTokens,
        reasoningEffort: reasoningEffort,
        topP: topP,
        topK: topK,
        minP: minP,
        topA: topA,
        frequencyPenalty: frequencyPenalty,
        presencePenalty: presencePenalty,
        repetitionPenalty: repetitionPenalty,
        seed: seed,
        stopSequences: stopSequences,
        supportsImageGeneration: supportsImageGeneration,
        zdrEnabled: zdrEnabled,
        webSearchEnabled: webSearchEnabled,
        webSearchSettings: webSearchSettings,
        tools: tools,
        serverTools: serverTools,
        promptCache: promptCache,
      );
      if (isFreeTier) {
        await fitFreeTierContext(requestData, forceTrim: forceFreeTierTrim);
      }
      _logStreamRequestShape(
        modelId: modelId,
        messages: messages,
        requestData: requestData,
        tools: tools,
      );

      final response = await _dio.post<ResponseBody>(
        ApiConstants.openRouterChatEndpoint,
        data: requestData,
        cancelToken: cancelToken,
        options: Options(
          extra: {
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
            aiTransferSourceDataOption: {
              for (final message in messages) ...message.sourceData,
            },
            apiCallerRetriesFailureOption: callerLogsFailure,
            apiCallerParsesStreamFailureOption: true,
          },
          responseType: ResponseType.stream,
          headers: isFreeTier && freeTierPurpose != null
              ? {'x-free-tier-purpose': freeTierPurpose}
              : null,
        ),
      );
      onRequestAccepted?.call();

      final decoder = OpenRouterResponseDecoder(
        supportsImageGeneration: supportsImageGeneration,
        webSearchEnabled: webSearchEnabled,
        serverToolsEnabled: serverTools?.isNotEmpty ?? false,
        onServerToolActivity: onServerToolActivity,
        captureProviderReplay: captureProviderReplay,
      );

      var terminal = false;
      await for (final event in parseSseEvents(
        response.data!.stream,
        maxLineLength: supportsImageGeneration
            ? openRouterImageSseMaxLineLength
            : openRouterSseMaxLineLength,
        onDone: () {
          if (decoder.hasPendingToolCalls) {
            throw OpenRouterException(
              'The provider did not complete its function calls.',
              code: ApiErrorCode.apiError,
            );
          }
          terminal = true;
        },
      )) {
        StreamingChunk? chunk;
        try {
          chunk = decoder.decode(event);
        } on InvalidCompletedFunctionToolCalls {
          final metadata = decoder.decodeMetadata(event);
          if (metadata != null) yield metadata;
          throw _InvalidOpenRouterFunctionCompletion();
        } on OpenRouterException {
          final metadata = decoder.decodeMetadata(event);
          if (metadata != null) yield metadata;
          // In-stream {"error": {...}} frames carry the API's user-facing
          // message + classified code; surface them to the caller instead
          // of swallowing. The outer `catch (e)` below has an
          // `is OpenRouterException` rethrow so the listener's onError
          // sees the exception unchanged.
          rethrow;
        } catch (e) {
          final metadata = decoder.decodeMetadata(event);
          if (metadata != null) yield metadata;
          // An accepted request cannot safely recover a lost answer/tool
          // event. Surface the interruption without payload diagnostics.
          throw OpenRouterException(
            'Malformed response event.',
            code: ApiErrorCode.apiError,
          );
        }
        if (chunk != null) {
          if (chunk.finishReason case final reason?) {
            if (!isSupportedChatFinishReason(reason)) {
              // Retain billing provenance from the rejected terminal event,
              // without publishing its answer or executable tool payload.
              if (chunk.generationId != null || chunk.usage != null) {
                yield StreamingChunk(
                  generationId: chunk.generationId,
                  usage: chunk.usage,
                );
              }
              throw OpenRouterException(
                'The provider did not complete the response.',
                code: ApiErrorCode.apiError,
              );
            }
            terminal = true;
          }
          yield chunk;
        }
      }
      if (decoder.hasPendingToolCalls && !(cancelToken?.isCancelled ?? false)) {
        throw OpenRouterException(
          'The provider did not complete its function calls.',
          code: ApiErrorCode.apiError,
        );
      }
      if (!terminal && !(cancelToken?.isCancelled ?? false)) {
        throw OpenRouterException(
          'The response ended before completion.',
          code: ApiErrorCode.networkError,
        );
      }
    } on DioException catch (e) {
      // A cancellation we asked for is the caller getting what it wanted, not
      // a provider failure: end the stream quietly so nothing logs a failure,
      // shows an error, or schedules a retry.
      if (e.type == DioExceptionType.cancel &&
          (cancelToken?.isCancelled ?? false)) {
        return;
      }
      if (e.error is AiTransferAdmissionException) throw e.error!;
      throw await handleOpenRouterDioErrorAsync(e, freeTier: isFreeTier);
    } on HttpException catch (e) {
      // Handle connection closed mid-stream. Only a warning when the caller
      // either retries this attempt or records the terminal failure itself.
      AppLogger.instance.event(
        callerLogsFailure
            ? LogEvents.apiProviderDegraded
            : LogEvents.apiProviderFailed,
        fields: _openRouterFields(
          operation: 'message_stream_connection',
          errorCode: AppErrorCode.providerNetworkError,
        ),
        error: e,
      );
      throw OpenRouterException(
        'Connection interrupted. Please try again.',
        code: 'network_error',
        rawMessage: e.message,
      );
    } on SseProtocolException catch (e) {
      // An event over the line bound is lost whole: the generation already
      // ran upstream, and resending it would bill again for the same event.
      AppLogger.instance.event(
        callerLogsFailure
            ? LogEvents.apiProviderDegraded
            : LogEvents.apiProviderFailed,
        fields: _openRouterFields(
          operation: 'message_stream_process',
          errorCode: e.errorCode,
        ),
        error: e,
      );
      throw OpenRouterException(
        'The response was too large to process.',
        code: ApiErrorCode.responseTooLarge,
      );
    } catch (e, stack) {
      // The stream owner records the contextual refusal once.
      if (e is OpenRouterException) {
        Error.throwWithStackTrace(isFreeTier ? e.forFreeTier() : e, stack);
      }
      if (e is AiTransferAdmissionException) {
        rethrow;
      }
      AppLogger.instance.event(
        callerLogsFailure
            ? LogEvents.apiProviderDegraded
            : LogEvents.apiProviderFailed,
        fields: _openRouterFields(
          operation: 'message_stream_process',
          errorCode: AppErrorCode.apiUnclassified,
        ),
        error: e,
      );
      throw OpenRouterException(
        'An error occurred while processing the response.',
        code: 'stream_error',
        rawMessage: e.toString(),
      );
    }
  }

  /// Generate an image using an image generation model
  /// Returns the URL of the generated image
  Future<GeneratedImage> generateImage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required String prompt,
    String? negativePrompt,
    int? width,
    int? height,
  }) async {
    _credential.requireValid();
    try {
      final messages = [ChatMessage(role: 'user', content: prompt)];
      final requestMessages = chatMessagesWithAiSafetyPolicy(messages);

      final response = await _dio.post(
        ApiConstants.openRouterChatEndpoint,
        options: Options(
          extra: {
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
          },
        ),
        data: {
          'model': modelId,
          'messages': requestMessages.map((m) => m.toJson()).toList(),
          // Without it image-output models answer in text only.
          'modalities': ['text', 'image'],
          'negative_prompt': ?negativePrompt,
          'width': ?width,
          'height': ?height,
        },
      );

      final choices = response.data['choices'] as List;
      if (choices.isEmpty) {
        throw OpenRouterException('No response from model');
      }

      final message = choices[0]['message'] as Map<String, dynamic>;
      final content = message['content'];

      // `message.images` data URLs first, then a URL written in the text.
      String? imageUrl = openRouterImageUrls(message).firstOrNull;

      if (imageUrl == null && content is String) {
        // Try to extract URL from markdown or plain text
        final urlRegex = RegExp(
          r'https?://[^\s\)]+\.(png|jpg|jpeg|webp|gif)',
          caseSensitive: false,
        );
        final match = urlRegex.firstMatch(content);
        if (match != null) {
          imageUrl = match.group(0);
        } else {
          // Maybe the content is just a URL
          if (content.startsWith('http')) {
            imageUrl = content.trim();
          }
        }
      }

      if (imageUrl == null) {
        throw OpenRouterException('No image URL found in response');
      }

      return GeneratedImage(url: imageUrl, prompt: prompt, modelId: modelId);
    } on DioException catch (e) {
      throw _handleError(e);
    }
  }

  /// Get account balance and usage information
  Future<OpenRouterBalance> getBalance() async {
    _credential.requireValid();
    if (isFreeTier) {
      throw OpenRouterException('Balance not available on free tier');
    }

    try {
      final response = await _dio.get<Map<String, dynamic>>(
        ApiConstants.openRouterKeyEndpoint,
      );

      final data = response.data?['data'] as Map<String, dynamic>?;
      if (data == null) {
        throw OpenRouterException('Invalid balance response');
      }

      return OpenRouterBalance.fromJson(data);
    } on DioException catch (e) {
      throw _handleError(e);
    }
  }

  /// Metadata requests are short reads, unlike a streamed model response.
  static const generationInfoTimeout = Duration(seconds: 3);

  /// Get generation cost and metadata for a specific generation ID
  /// Returns null if the generation is not found or not ready yet
  ///
  /// OpenRouter answers 404 until a finished generation has been indexed,
  /// which routinely takes several seconds. That is an expected "not yet"
  /// answer the callers poll through, not a provider failure, so it is
  /// accepted as a response instead of surfacing as a logged HTTP error on
  /// every attempt. Callers own the terminal outcome of their polling.
  Future<GenerationInfo?> getGenerationInfo(String generationId) async {
    _credential.requireValid();
    if (isFreeTier) {
      AppLogger.instance.event(
        LogEvents.apiGenerationCostTrace,
        fields: _openRouterFields(phase: 'free_tier_skipped'),
      );
      return null;
    }

    final cancelToken = CancelToken();
    try {
      final response = await bounded(
        _dio.get<Object?>(
          '/generation',
          queryParameters: {'id': generationId},
          cancelToken: cancelToken,
          options: Options(validateStatus: _isGenerationLookupStatus),
        ),
        within: generationInfoTimeout,
        onTimeout: LogEvents.chatRecordingSettlementTimedOut,
      );
      if (response.statusCode == 404) return null;

      final body = response.data;
      final data = body is Map<String, dynamic> ? body['data'] : null;
      if (data is! Map<String, dynamic>) {
        return null;
      }

      return GenerationInfo.fromJson(data);
    } on DioException catch (e) {
      throw _handleError(e);
    } finally {
      // Retire the actual HTTP request too, not just the caller's wait.
      cancelToken.cancel();
    }
  }

  static bool _isGenerationLookupStatus(int? status) =>
      status != null && ((status >= 200 && status < 300) || status == 404);

  OpenRouterException _handleError(DioException e) {
    if (e.error is AiTransferAdmissionException) throw e.error!;
    return handleOpenRouterDioError(e, freeTier: isFreeTier);
  }

  void _logStreamRequestShape({
    required String modelId,
    required List<ChatMessage> messages,
    required Map<String, dynamic> requestData,
    required List<Map<String, dynamic>>? tools,
  }) {
    final roleCounts = <String, int>{};
    for (final message in messages) {
      roleCounts.update(message.role, (count) => count + 1, ifAbsent: () => 1);
    }
    final toolNames = (tools ?? const <Map<String, dynamic>>[])
        .map((tool) {
          final function = tool['function'];
          if (function is Map) return function['name']?.toString();
          return null;
        })
        .whereType<String>()
        .toList(growable: false);
    final optionalParams = requestData.keys
        .where((key) => key != 'model' && key != 'messages')
        .toList(growable: false);
    AppLogger.instance.event(
      LogEvents.apiMessageStreamRequestShapeTrace,
      fields: _openRouterFields(
        modelId: modelId,
        extra: {
          'messageCount': LogValue.count(messages.length),
          'systemCount': LogValue.count(roleCounts['system'] ?? 0),
          'userCount': LogValue.count(roleCounts['user'] ?? 0),
          'assistantCount': LogValue.count(roleCounts['assistant'] ?? 0),
          'toolMessageCount': LogValue.count(roleCounts['tool'] ?? 0),
          'toolCount': LogValue.count(toolNames.length),
          'parameterCount': LogValue.count(optionalParams.length),
        },
      ),
    );
  }
}

/// Keeps the existing provider exception contract and bounded-retry identity.
class _InvalidOpenRouterFunctionCompletion extends OpenRouterException
    implements CompletedFunctionCallFailure {
  _InvalidOpenRouterFunctionCompletion()
    : super('Malformed response event.', code: ApiErrorCode.apiError);
}
