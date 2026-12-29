// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:dio/dio.dart';

import '../../core/errors/exceptions.dart';
import '../../features/chat/domain/conversation_icon_catalog.dart';
import '../icon_classifier/conversation_icon_classifier.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../api/openai_service.dart';
import '../api/gemini_service.dart';
import '../../features/self_hosted/data/providers/self_hosted_providers.dart';
import '../api/codex_service.dart';
import '../api/openrouter_service.dart';
import '../cost/generation_cost_recorder.dart';
import '../free_tier/free_tier_service.dart';
import '../helpers/helper_model_notifier.dart';
import '../helpers/helper_model_settings.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../privacy/privacy_settings_provider.dart';
import '../privacy/ai_transfer_client_admission.dart';
import '../subscription/subscription_providers.dart';
import '../privacy/ai_transfer_consent_provider.dart';
import '../../core/config/locale_provider.dart';
import '../../features/chat/presentation/widgets/conversation_icon.dart';
import '../../features/models/data/capabilities/model_capability_resolver.dart';
import '../../features/models/data/capabilities/model_capability_table.dart';
import '../../features/models/data/capabilities/model_family_id.dart';
import '../../features/models/data/providers/model_capability_overrides_provider.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../../features/models/domain/model_capability.dart';

/// Identity of the original transport, including its endpoint or free-tier mode.
typedef TitleRecipient = ({UnifiedModel model, Object client});

/// Result of title + icon generation. The `emoji` field is reused as the
/// storage column on `conversations`; for redesign-era picks we encode an
/// `phosphor:<icon-name>@<hue>` string. Legacy callers that still emit a
/// raw emoji (e.g., older models that ignore the new prompt) keep working.
class TitleGenerationResult {
  final String title;
  final String? emoji;

  const TitleGenerationResult({required this.title, this.emoji});
}

/// Service for generating chat titles and emojis.
///
/// Reads enabled/model settings from [helperModelSettingsProvider]
/// (chatNamingEnabled / chatNamingModelKey).
class TitleGenerationService {
  final Ref _ref;

  TitleGenerationService(this._ref);

  /// Generate a title and emoji for a conversation based on the first user message
  ///
  /// [parentAdmission] is the admission of the send that triggered this
  /// title, so that send's own unknown cost does not refuse it.
  Future<TitleGenerationResult?> generateTitleAndEmoji(
    String firstMessage, {
    TitleRecipient? recipient,
    AiTransferConsentOperation? transferOperation,
    GenerationAdmissionReservation? parentAdmission,
    PrivacyPolicyRequest? privacyPolicy,
    bool Function()? requestIsCurrent,
    Future<void>? cancellationSignal,
  }) async {
    transferOperation ??= _ref
        .read(aiTransferConsentServiceProvider)
        ?.beginOperation();
    final policy =
        privacyPolicy ??
        await _readMetadata<PrivacyPolicyRequest>(
          () => waitForPrivacyPolicy(
            settings: _ref.read(privacySettingsProvider.notifier),
            readProDecision: () => _ref.read(entitlementAccessProvider).pro,
            ownerIsCurrent: () =>
                _ref.mounted && (requestIsCurrent?.call() ?? true),
          ),
          requestIsCurrent: requestIsCurrent,
          cancellationSignal: cancellationSignal,
        );
    // Wait for settings to load from SharedPreferences before checking
    // This fixes a bug where the first chat after app startup wouldn't get a title
    await _readMetadata(
      () => _ref.read(helperModelSettingsProvider.notifier).waitForLoad(),
      requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
      cancellationSignal: cancellationSignal,
    );

    final settings = _ref.read(helperModelSettingsProvider);
    if (!settings.chatNamingEnabled || settings.chatNamingModelKey == null) {
      return null;
    }

    final parentCurrent = requestIsCurrent;
    requestIsCurrent = () =>
        (parentCurrent?.call() ?? true) &&
        identical(settings, _ref.read(helperModelSettingsProvider));
    final (key, client, automaticModel) = _route(settings, recipient);
    final parts = key.split(':');
    if (parts.length < 2) return null;

    final providerName = parts[0];
    final modelId = parts.sublist(1).join(':'); // Handle model IDs with colons
    final retentionQualified =
        policy.zdrEnabled && _retentionQualified(providerName, modelId);
    if (!_isCurrent(policy, requestIsCurrent)) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    policy.requireRecipient(zeroRetentionQualified: retentionQualified);

    final iconList = phosphorIconNames().join(', ');
    final locale = _ref.read(localeProvider.notifier).getEffectiveLocale();
    final lang = AppLocales.getEnglishName(locale);
    final prompt =
        '''Generate a very short, concise title (max 5 words), pick a Phosphor icon, and pick a hue token for this chat.
IMPORTANT: The title MUST be written in $lang. Do not translate the user's message; do not switch languages even if the message is in another language. The TITLE must be in $lang.

User message: "$firstMessage"

Available Phosphor icon names (pick the most specific one that fits the topic): $iconList
Available hue tokens (pick the one that best matches the topic; navy is the safe default):
- navy → system, infrastructure, billing, privacy, default
- teal → analytics, data, planning, retros
- amber → travel, food, lifestyle, reading
- rose → writing, personal, relationships, health
- violet → creative, ideas, notes, journaling
- green → research, experiments, growth, finance
- cyan → code, engineering, technical

Format your response exactly like this, on three separate lines:
ICON: [icon-name]
HUE: [hue-token]
TITLE: [title in $lang]''';

    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.chatTitleGenerationStarted,
      fields: {
        'phase': LogValue.token('text'),
        'provider': LogValue.token(providerName),
      },
    );
    final cancellation = _TitleCancellation(cancellationSignal);
    try {
      String response = '';
      var refused = false;

      if (providerName == 'chatGpt') {
        final service = await _readMetadata(
          () => _ref.read(asyncCodexServiceProvider.future),
          expectedClient: client,
          requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
          cancellationSignal: cancellationSignal,
        );
        if (service == null) return null;
        policy.requireCurrent();
        await for (final chunk in service.streamMessage(
          cancelToken: cancellation.token,
          transferPurpose: AiTransferPurpose.title,
          transferOperation: transferOperation,
          requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
          modelId: modelId,
          messages: [ChatMessage(role: 'user', content: prompt)],
          maxTokens: 100,
          reasoningEffort: automaticModel?.supportsReasoning == true
              ? 'low'
              : null,
        )) {
          if (_incomplete(chunk.finishReason)) refused = true;
          if (chunk.content != null) response += chunk.content!;
        }
      } else if (providerName == 'openAi') {
        final service = await _readMetadata(
          () => _ref.read(asyncOpenAIServiceProvider.future),
          expectedClient: client,
          requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
          cancellationSignal: cancellationSignal,
        );
        if (service == null) return null;

        final effort = _openAiTitleEffort(automaticModel);
        final messages = [OpenAIChatMessage(role: 'user', content: prompt)];

        await _ref
            .read(generationCostRecorderProvider)
            .runPaid<void>(
              provider: ApiProviderType.openAi,
              modelId: modelId,
              parent: parentAdmission,
              request: (attempt) async {
                attempt.checkBeforeDispatch(policy.requireCurrent);
                await attempt.consumeSingleStream(
                  () => service.streamMessage(
                    cancelToken: cancellation.token,
                    transferPurpose: AiTransferPurpose.title,
                    transferOperation: transferOperation,
                    requestIsCurrent: () =>
                        _isCurrent(policy, requestIsCurrent),
                    modelId: modelId,
                    messages: messages,
                    maxTokens:
                        automaticModel?.supportsReasoning == true &&
                            effort != 'none'
                        ? 256
                        : 100,
                    reasoningEffort: effort,
                  ),
                  (chunk) {
                    if (_incomplete(chunk.finishReason)) refused = true;
                    if (chunk.content != null) {
                      response += chunk.content!;
                    }
                  },
                );
              },
            );
      } else if (providerName == 'google') {
        final service = await _readMetadata(
          () => _ref.read(asyncGeminiServiceProvider.future),
          expectedClient: client,
          requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
          cancellationSignal: cancellationSignal,
        );
        if (service == null) {
          throw const FormatException('Naming service unavailable');
        }
        await _ref
            .read(generationCostRecorderProvider)
            .runPaid<void>(
              provider: ApiProviderType.google,
              modelId: modelId,
              parent: parentAdmission,
              request: (attempt) async {
                attempt.checkBeforeDispatch(policy.requireCurrent);
                await attempt.consumeSingleStream(
                  () => service.streamMessage(
                    modelId: modelId,
                    messages: [
                      GeminiChatMessage(role: 'user', content: prompt),
                    ],
                    // Gemini counts thinking against the same output limit.
                    maxTokens: automaticModel?.supportsReasoning == true
                        ? 512
                        : 100,
                    cancelToken: cancellation.token,
                    transferPurpose: AiTransferPurpose.title,
                    transferOperation: transferOperation,
                    requestIsCurrent: () =>
                        _isCurrent(policy, requestIsCurrent),
                  ),
                  (chunk) {
                    if (_incomplete(chunk.finishReason)) refused = true;
                    if (chunk.content != null) response += chunk.content!;
                  },
                );
              },
            );
      } else if (providerName == 'selfHosted') {
        // The catalog prefixes the server's model ID with its endpoint ID.
        final slash = modelId.indexOf('/');
        if (slash <= 0 || slash == modelId.length - 1) {
          throw const FormatException('Invalid naming model ID');
        }
        final service = await _readMetadata(
          () => _ref.read(
            selfHostedServiceProvider(modelId.substring(0, slash)).future,
          ),
          expectedClient: client,
          requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
          cancellationSignal: cancellationSignal,
        );
        if (service == null) {
          throw const FormatException('Naming service unavailable');
        }
        policy.requireCurrent();
        await for (final chunk in service.streamMessage(
          modelId: modelId.substring(slash + 1),
          messages: [
            {'role': 'user', 'content': prompt},
          ],
          maxTokens: 100,
          cancelToken: cancellation.token,
          transferPurpose: AiTransferPurpose.title,
          transferOperation: transferOperation,
          requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
        )) {
          if (_incomplete(chunk.finishReason)) refused = true;
          if (chunk.content != null) response += chunk.content!;
        }
      } else if (providerName == 'openRouter') {
        final service = await _readMetadata(
          () => _ref.read(asyncOpenRouterServiceProvider.future),
          expectedClient: client,
          requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
          cancellationSignal: cancellationSignal,
        );
        if (service == null) return null;
        final isFreeTier = service.isFreeTier;
        if (!_isCurrent(policy, requestIsCurrent)) {
          throw const AiTransferAdmissionException(
            AiTransferAdmissionFailure.contextChanged,
          );
        }
        policy.requireRecipient(
          zeroRetentionQualified: retentionQualified && !isFreeTier,
        );
        final requestModelId = isFreeTier ? freeTierNamingModelId : modelId;

        final messages = [ChatMessage(role: 'user', content: prompt)];

        // Apply ZDR privacy setting for title generation too
        final zdrEnabled = policy.zdrEnabled;

        await _ref
            .read(generationCostRecorderProvider)
            .runPaid<void>(
              provider: ApiProviderType.openRouter,
              modelId: requestModelId,
              service: service,
              free: isFreeTier,
              parent: parentAdmission,
              request: (attempt) async {
                attempt.checkBeforeDispatch(() {
                  if (!_isCurrent(policy, requestIsCurrent)) {
                    throw const AiTransferAdmissionException(
                      AiTransferAdmissionFailure.contextChanged,
                    );
                  }
                  policy.requireRecipient(
                    zeroRetentionQualified: retentionQualified && !isFreeTier,
                  );
                });
                await attempt.consumeSingleStream(
                  () => service.streamMessage(
                    cancelToken: cancellation.token,
                    transferPurpose: AiTransferPurpose.title,
                    transferOperation: transferOperation,
                    requestIsCurrent: () =>
                        _isCurrent(policy, requestIsCurrent),
                    modelId: requestModelId,
                    messages: messages,
                    freeTierPurpose: isFreeTier ? freeTierNamingPurpose : null,
                    maxTokens: 100,
                    zdrEnabled: zdrEnabled,
                  ),
                  (chunk) {
                    if (_incomplete(chunk.finishReason)) refused = true;
                    if (chunk.content != null) {
                      response += chunk.content!;
                    }
                  },
                );
              },
            );
      } else {
        return null;
      }

      cancellation.requireActive();
      if (refused) throw const FormatException('Refused title');
      final result = await _completeIcon(_parseResponse(response.trim()));
      cancellation.requireActive();
      if (!_isCurrent(policy, requestIsCurrent)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      final iconKind = result.emoji == null
          ? 'none'
          : (result.emoji!.startsWith('phosphor:') ? 'phosphor' : 'emoji');
      AppLogger.instance.event(
        LogEvents.chatTitleGenerationTrace,
        fields: {
          'phase': LogValue.token('text_complete'),
          'titleLength': LogValue.count(result.title.length),
          'iconKind': LogValue.token(iconKind),
          'language': LogValue.token(lang),
        },
      );
      AppLogger.instance.event(
        LogEvents.chatTitleGenerationOk,
        fields: {
          'phase': LogValue.token('text'),
          'provider': LogValue.token(providerName),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return result;
    } on AiTransferAdmissionException {
      rethrow;
    } catch (e) {
      cancellation.requireActive();
      // Log error for debugging but don't crash - title generation is not critical
      AppLogger.instance.event(
        LogEvents.chatTitleGenerationDegraded,
        fields: {
          'phase': LogValue.token('text'),
          'provider': LogValue.token(providerName),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(
            e is LoggableError
                ? e.errorCode
                : e is FormatException
                ? AppErrorCode.operationInvalidFormat
                : AppErrorCode.asyncReadFailed,
          ),
        },
      );
      return null;
    } finally {
      cancellation.finish();
    }
  }

  /// Generate a title and emoji for a conversation based on audio content
  /// Falls back to default "Voice message" if model doesn't support audio
  Future<TitleGenerationResult?> generateTitleFromAudio(
    String audioPath, {
    TitleRecipient? recipient,
    AiTransferConsentOperation? transferOperation,
    GenerationAdmissionReservation? parentAdmission,
    PrivacyPolicyRequest? privacyPolicy,
    bool Function()? requestIsCurrent,
    Future<void>? cancellationSignal,
  }) async {
    final logger = AppLogger.instance;
    final stopwatch = Stopwatch()..start();
    transferOperation ??= _ref
        .read(aiTransferConsentServiceProvider)
        ?.beginOperation();
    final policy =
        privacyPolicy ??
        await _readMetadata<PrivacyPolicyRequest>(
          () => waitForPrivacyPolicy(
            settings: _ref.read(privacySettingsProvider.notifier),
            readProDecision: () => _ref.read(entitlementAccessProvider).pro,
            ownerIsCurrent: () =>
                _ref.mounted && (requestIsCurrent?.call() ?? true),
          ),
          requestIsCurrent: requestIsCurrent,
          cancellationSignal: cancellationSignal,
        );

    await _readMetadata(
      () => _ref.read(helperModelSettingsProvider.notifier).waitForLoad(),
      requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
      cancellationSignal: cancellationSignal,
    );

    final settings = _ref.read(helperModelSettingsProvider);
    if (!settings.chatNamingEnabled || settings.chatNamingModelKey == null) {
      logger.event(
        LogEvents.chatTitleGenerationTrace,
        fields: {'phase': LogValue.token('audio_disabled')},
      );
      return null;
    }

    final parentCurrent = requestIsCurrent;
    requestIsCurrent = () =>
        (parentCurrent?.call() ?? true) &&
        identical(settings, _ref.read(helperModelSettingsProvider));
    final (key, client, _) = _route(settings, recipient);
    final parts = key.split(':');
    if (parts.length < 2) {
      logger.event(
        LogEvents.chatTitleGenerationDegraded,
        fields: {'phase': LogValue.token('audio_model_key_invalid')},
      );
      return null;
    }

    final providerName = parts[0];
    final modelId = parts.sublist(1).join(':');
    final retentionQualified =
        policy.zdrEnabled && _retentionQualified(providerName, modelId);
    if (!_isCurrent(policy, requestIsCurrent)) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    policy.requireRecipient(zeroRetentionQualified: retentionQualified);

    logger.event(
      LogEvents.chatTitleGenerationStarted,
      fields: {
        'phase': LogValue.token('audio'),
        'modelId': LogValue.token(modelId),
        'provider': LogValue.token(providerName),
      },
    );

    // Check if model supports audio
    final modelSupportsAudio = await _readMetadata(
      () => _checkModelSupportsAudio(providerName, modelId),
      requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
      cancellationSignal: cancellationSignal,
    );
    if (!modelSupportsAudio) {
      logger.event(
        LogEvents.chatTitleGenerationObserved,
        fields: {
          'phase': LogValue.token('audio_unsupported'),
          'modelId': LogValue.token(modelId),
        },
      );
      return null; // Caller will use default "Voice message" title
    }

    final cancellation = _TitleCancellation(cancellationSignal);
    try {
      // Preparation must recover to the caller's text fallback on I/O failure.
      if (!_isCurrent(policy, requestIsCurrent)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      final audioFile = File(audioPath);
      const maxBytes = 500 * 1024;
      final prefix = BytesBuilder(copy: false);
      await for (final chunk in audioFile.openRead(0, maxBytes + 1)) {
        cancellation.requireActive();
        prefix.add(chunk);
      }
      final audioBytes = prefix.takeBytes();
      cancellation.requireActive();
      if (!_isCurrent(policy, requestIsCurrent)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      final limitedBytes = _limitAudio(audioBytes, maxBytes);
      final base64Audio = base64Encode(limitedBytes);

      // Determine audio format from extension
      final extension = p
          .extension(audioPath)
          .toLowerCase()
          .replaceAll('.', '');
      final audioFormat = extension.isEmpty ? 'wav' : extension;

      logger.event(
        LogEvents.chatTitleGenerationTrace,
        fields: {
          'phase': LogValue.token('audio_prepared'),
          'audioFormat': LogValue.token(audioFormat),
          'readBytes': LogValue.count(audioBytes.length),
          'sentBytes': LogValue.count(limitedBytes.length),
        },
      );

      final iconList = phosphorIconNames().join(', ');
      final locale = _ref.read(localeProvider.notifier).getEffectiveLocale();
      final lang = AppLocales.getEnglishName(locale);
      final prompt =
          '''Listen to this voice message and generate a very short, concise title (max 5 words), then pick a Phosphor icon name and hue token that fit the topic.
IMPORTANT: The title MUST be written in $lang. Do not translate the audio; do not switch languages even if the speaker is in another language. The TITLE must be in $lang.

Available Phosphor icon names: $iconList
Hue tokens: navy, teal, amber, rose, violet, green, cyan (navy is the safe default).

Format your response exactly like this, on three separate lines:
ICON: [icon-name]
HUE: [hue-token]
TITLE: [title in $lang]''';

      String response = '';
      var refused = false;

      if (providerName == 'openRouter') {
        final service = await _readMetadata(
          () => _ref.read(asyncOpenRouterServiceProvider.future),
          expectedClient: client,
          requestIsCurrent: () => _isCurrent(policy, requestIsCurrent),
          cancellationSignal: cancellationSignal,
        );
        if (service == null) {
          logger.event(
            LogEvents.chatTitleGenerationDegraded,
            fields: {
              'phase': LogValue.token('audio_service_unavailable'),
              'provider': LogValue.token(providerName),
            },
          );
          return null;
        }
        final isFreeTier = service.isFreeTier;
        if (!_isCurrent(policy, requestIsCurrent)) {
          throw const AiTransferAdmissionException(
            AiTransferAdmissionFailure.contextChanged,
          );
        }
        policy.requireRecipient(
          zeroRetentionQualified: retentionQualified && !isFreeTier,
        );
        final requestModelId = isFreeTier ? freeTierNamingModelId : modelId;

        final messages = [
          ChatMessage(
            role: 'user',
            content: prompt,
            audioFiles: [
              AudioAttachment(base64Data: base64Audio, format: audioFormat),
            ],
          ),
        ];

        final zdrEnabled = policy.zdrEnabled;

        await _ref
            .read(generationCostRecorderProvider)
            .runPaid<void>(
              provider: ApiProviderType.openRouter,
              modelId: requestModelId,
              service: service,
              free: isFreeTier,
              parent: parentAdmission,
              request: (attempt) async {
                attempt.checkBeforeDispatch(() {
                  if (!_isCurrent(policy, requestIsCurrent)) {
                    throw const AiTransferAdmissionException(
                      AiTransferAdmissionFailure.contextChanged,
                    );
                  }
                  policy.requireRecipient(
                    zeroRetentionQualified: retentionQualified && !isFreeTier,
                  );
                });
                await attempt.consumeSingleStream(
                  () => service.streamMessage(
                    cancelToken: cancellation.token,
                    transferPurpose: AiTransferPurpose.title,
                    transferOperation: transferOperation,
                    requestIsCurrent: () =>
                        _isCurrent(policy, requestIsCurrent),
                    modelId: requestModelId,
                    messages: messages,
                    freeTierPurpose: isFreeTier ? freeTierNamingPurpose : null,
                    maxTokens: 100,
                    zdrEnabled: zdrEnabled,
                  ),
                  (chunk) {
                    if (_incomplete(chunk.finishReason)) refused = true;
                    if (chunk.content != null) {
                      response += chunk.content!;
                    }
                  },
                );
              },
            );
      } else if (providerName == 'openAi') {
        // OpenAI direct API - audio support varies by model
        // For now, fall back to default for OpenAI since audio API is different
        logger.event(
          LogEvents.chatTitleGenerationObserved,
          fields: {
            'phase': LogValue.token('audio_provider_unsupported'),
            'provider': LogValue.token(providerName),
          },
        );
        return null;
      } else {
        logger.event(
          LogEvents.chatTitleGenerationDegraded,
          fields: {
            'phase': LogValue.token('audio_provider_unknown'),
            'provider': LogValue.token(providerName),
          },
        );
        return null;
      }

      cancellation.requireActive();
      stopwatch.stop();

      if (refused) throw const FormatException('Refused title');
      final result = await _completeIcon(_parseResponse(response.trim()));
      cancellation.requireActive();
      if (!_isCurrent(policy, requestIsCurrent)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      final iconKind = result.emoji == null
          ? 'none'
          : (result.emoji!.startsWith('phosphor:') ? 'phosphor' : 'emoji');

      logger.event(
        LogEvents.chatTitleGenerationOk,
        fields: {
          'phase': LogValue.token('audio'),
          'titleLength': LogValue.count(result.title.length),
          'iconKind': LogValue.token(iconKind),
          'language': LogValue.token(lang),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );

      return result;
    } on AiTransferAdmissionException {
      rethrow;
    } catch (e) {
      cancellation.requireActive();
      stopwatch.stop();

      logger.event(
        LogEvents.chatTitleGenerationFailed,
        fields: {
          'phase': LogValue.token('audio'),
          'modelId': LogValue.token(modelId),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(
            e is LoggableError
                ? e.errorCode
                : e is FormatException
                ? AppErrorCode.operationInvalidFormat
                : AppErrorCode.asyncReadFailed,
          ),
        },
      );
      return null;
    } finally {
      cancellation.finish();
    }
  }

  static bool _incomplete(String? reason) =>
      reason == 'content_filter' || reason == 'length';

  static String? _openAiTitleEffort(UnifiedModel? model) {
    if (model == null || !model.supportsReasoning) return null;
    final family = ParsedModelId.parse('openai', model.id);
    if (family == null || family.tags.contains('pro')) return null;
    if (family.family == 'gpt' && !family.tags.contains('codex')) {
      final version = family.version;
      if (version == ModelVersion.parse('5')) return 'minimal';
      if (version != null && version >= ModelVersion.parse('5.1')) {
        return 'none';
      }
    }
    if (family.family == 'o' &&
        family.version == ModelVersion.parse('1') &&
        (family.tags.contains('mini') || family.tags.contains('preview'))) {
      return null;
    }
    return 'low';
  }

  (String, Object?, UnifiedModel?) _route(
    HelperModelSettings settings,
    TitleRecipient? recipient,
  ) {
    if (!settings.followsChat) {
      return (settings.chatNamingModelKey!, null, null);
    }
    if (recipient == null) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    final model = settings.automaticNamingModel(
      recipient.model,
      () => _ref.read(allModelsProvider),
    );
    return (
      model?.uniqueKey ?? settings.chatNamingModelKey!,
      recipient.client,
      model,
    );
  }

  /// Combines the parent request lifetime with the captured privacy authority.
  bool _isCurrent(
    PrivacyPolicyRequest policy,
    bool Function()? parentCurrent,
  ) => _ref.mounted && (parentCurrent?.call() ?? true) && policy.isCurrent;

  Future<T> _readMetadata<T>(
    Future<T> Function() read, {
    Object? expectedClient,
    required bool Function()? requestIsCurrent,
    required Future<void>? cancellationSignal,
  }) async {
    void requireCurrent() {
      if (!_ref.mounted || requestIsCurrent?.call() == false) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
    }

    requireCurrent();
    final result = cancellationSignal == null
        ? await Future<T>.sync(read)
        : await Future.any<T>([
            Future<T>.sync(read),
            cancellationSignal.then<T>(
              (_) => throw const AiTransferAdmissionException(
                AiTransferAdmissionFailure.contextChanged,
              ),
            ),
          ]);
    requireCurrent();
    // Settling a free chat refreshes quota and rebuilds the proxy client.
    // Keyed clients must still be the exact instance used by the send.
    final refreshedProxy =
        expectedClient is OpenRouterService &&
        expectedClient.isFreeTier &&
        result is OpenRouterService &&
        result.isFreeTier;
    if (expectedClient != null &&
        !identical(result, expectedClient) &&
        !refreshedProxy) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    return result;
  }

  /// Only an explicitly qualified catalog route can honor saved retention.
  bool _retentionQualified(String providerName, String modelId) =>
      providerName == ApiProviderType.openRouter.name &&
      _ref
          .read(allModelsProvider)
          .any(
            (model) =>
                model.provider == ApiProviderType.openRouter &&
                model.id == modelId &&
                model.supportsZdr,
          );

  /// Whether the naming model accepts audio input.
  ///
  /// Reads the catalog's resolved flag, which already layers learned
  /// rejections and user overrides. Before the catalog has loaded, resolves
  /// the model directly against the OpenRouter catalog and bundled table:
  /// the same ranked sources, never an id-substring guess.
  Future<bool> _checkModelSupportsAudio(
    String providerName,
    String modelId,
  ) async {
    final logger = AppLogger.instance;
    final provider = ApiProviderType.values
        .where((type) => type.name.toLowerCase() == providerName.toLowerCase())
        .firstOrNull;
    if (provider == null) {
      logger.event(
        LogEvents.chatTitleGenerationTrace,
        fields: {
          'phase': LogValue.token('audio_support_unavailable'),
          'modelId': LogValue.token(modelId),
          'supportsAudio': LogValue.flag(false),
        },
      );
      return false;
    }

    final modelKey = '${provider.name}:$modelId';
    final catalogModel = _ref
        .read(allModelsProvider)
        .where((model) => model.uniqueKey == modelKey)
        .firstOrNull;
    if (catalogModel != null) {
      _logAudioSupport(
        modelId,
        catalogModel.supportsAudio,
        catalogModel.capabilities?.decisionFor(ModelCapability.audio)?.source,
      );
      return catalogModel.supportsAudio;
    }

    var catalog = OpenRouterCatalogIndex.empty;
    try {
      final orService = await _ref.read(asyncOpenRouterServiceProvider.future);
      if (orService != null) {
        catalog = OpenRouterCatalogIndex(await orService.getModels());
      }
    } catch (e) {
      logger.event(
        LogEvents.chatTitleGenerationTrace,
        fields: {
          'phase': LogValue.token('audio_support_api_error'),
          'modelId': LogValue.token(modelId),
          'errorRuntimeType': LogValue.errorType(e),
        },
        error: e,
      );
    }

    final declared = provider == ApiProviderType.openRouter
        ? catalog.crossReference(provider, modelId)
        : null;
    final resolution =
        ModelCapabilityResolver(
          table: _ref.read(modelCapabilityTableProvider),
          catalog: catalog,
        ).resolve(
          ModelCapabilityQuery(
            provider: provider,
            id: modelId,
            declared: declared == null
                ? const {}
                : OpenRouterCatalogIndex.declaredCapabilities(declared),
          ),
          overrides: _ref.read(modelCapabilityOverridesProvider),
        );
    final decision = resolution.decisionFor(ModelCapability.audio)!;
    _logAudioSupport(modelId, decision.supported, decision.source);
    return decision.supported;
  }

  void _logAudioSupport(
    String modelId,
    bool supportsAudio,
    CapabilitySource? source,
  ) {
    AppLogger.instance.event(
      LogEvents.chatTitleGenerationTrace,
      fields: {
        'phase': LogValue.token('audio_support_resolved'),
        'modelId': LogValue.token(modelId),
        'supportsAudio': LogValue.flag(supportsAudio),
        'source': LogValue.token(source?.name ?? 'unresolved'),
      },
    );
  }

  Future<TitleGenerationResult> _completeIcon(
    TitleGenerationResult result,
  ) async {
    if (ConversationIconCatalog.containsEncoded(result.emoji)) return result;
    AppLogger.instance.event(
      LogEvents.modelIconClassifierFallbackDegraded,
      fields: {
        'source': LogValue.token('native_fallback'),
        'reason': LogValue.token('missing_or_invalid_icon'),
        'errorRuntimeType': LogValue.errorType(const FormatException()),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    );
    final icon = await _ref
        .read(conversationIconClassifierProvider)
        .choose(result.title, source: IconSource.nativeFallback);
    return TitleGenerationResult(title: result.title, emoji: icon);
  }

  TitleGenerationResult _parseResponse(String response) {
    String? emoji; // legacy fallback when a model still emits raw emoji
    String? iconName;
    String? hueName;
    String? title;

    // Best-effort emoji scrape from the whole response (some models prepend
    // an emoji to the title even when we asked for icon/hue tokens).
    emoji = _extractEmoji(response);

    final lines = response
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();

    String? readAfterColon(String line) {
      final colonIndex = line.indexOf(':');
      if (colonIndex == -1) return null;
      final v = line.substring(colonIndex + 1).trim();
      return v.isEmpty ? null : v;
    }

    for (final line in lines) {
      final upper = line.toUpperCase();
      if (upper.startsWith('ICON:')) {
        final raw = readAfterColon(line);
        if (raw != null) iconName = _cleanToken(raw);
      } else if (upper.startsWith('HUE:')) {
        final raw = readAfterColon(line);
        if (raw != null) hueName = _cleanToken(raw);
      } else if (upper.startsWith('EMOJI:')) {
        final raw = readAfterColon(line);
        if (raw != null) {
          emoji = _extractEmoji(raw) ?? emoji;
        }
      } else if (upper.startsWith('TITLE:') && title == null) {
        final raw = readAfterColon(line);
        if (raw != null) title = _cleanTitle(raw);
      } else {
        // Never scrape reasoning, refusals or other unlabelled prose.
        throw const FormatException('Unexpected title response');
      }
    }

    if (title == null ||
        title.isEmpty ||
        title.contains('<') ||
        title.contains('>')) {
      throw const FormatException('Invalid title response');
    }

    String? encodedIcon;
    if (iconName != null && ConversationIconCatalog.byKey(iconName) != null) {
      final resolvedIcon = iconName;
      final hue = HueToken.parse(hueName);
      encodedIcon = ConversationIconSpec.encode(resolvedIcon, hue);
    } else if (emoji != null) {
      // Older model output — keep the raw emoji; the renderer will map it.
      encodedIcon = emoji;
    }

    return TitleGenerationResult(title: _boundTitle(title), emoji: encodedIcon);
  }

  String _boundTitle(String title) {
    if (title.length <= 255) return title;
    final buffer = StringBuffer();
    for (final cluster in title.characters) {
      if (buffer.length + cluster.length > 255) break;
      buffer.write(cluster);
    }
    AppLogger.instance.event(
      LogEvents.chatTitleGenerationDegraded,
      fields: {
        'phase': LogValue.token('title_length_limited'),
        'originalLength': LogValue.count(title.length),
        'errorRuntimeType': LogValue.errorType(const FormatException()),
        'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidFormat),
      },
    );
    // One pathological grapheme can itself exceed the storage limit.
    return buffer.isEmpty ? '…' : buffer.toString().trimRight();
  }

  /// Rebuild PCM WAV headers from a bounded prefix, preserving the source.
  Uint8List _limitAudio(Uint8List bytes, int maxBytes) {
    bool tag(int offset, String value) =>
        offset + 4 <= bytes.length &&
        String.fromCharCodes(bytes.sublist(offset, offset + 4)) == value;
    if (!tag(0, 'RIFF') || !tag(8, 'WAVE')) {
      if (bytes.length > maxBytes) {
        throw const FormatException('Audio exceeds naming upload bound');
      }
      return bytes;
    }
    final view = ByteData.sublistView(bytes);
    Uint8List? format;
    for (var offset = 12; offset + 8 <= bytes.length;) {
      final size = view.getUint32(offset + 4, Endian.little);
      final start = offset + 8;
      if (tag(offset, 'fmt ') && size >= 16 && start + size <= bytes.length) {
        format = Uint8List.sublistView(bytes, start, start + size);
      }
      if (tag(offset, 'data') && format != null) {
        final fmt = ByteData.sublistView(format);
        final alignment = fmt.getUint16(12, Endian.little);
        final byteRate = fmt.getUint32(8, Endian.little);
        if (fmt.getUint16(0, Endian.little) != 1 ||
            alignment == 0 ||
            byteRate == 0) {
          throw const FormatException('Unsupported naming WAV format');
        }
        final headerLength = 28 + format.length + (format.length.isOdd ? 1 : 0);
        var length = [
          size,
          bytes.length - start,
          byteRate * 10,
          maxBytes - headerLength - 1,
        ].reduce((a, b) => a < b ? a : b);
        length -= length % alignment;
        if (length <= 0) throw const FormatException('Empty naming WAV');
        final output = Uint8List(
          headerLength + length + (length.isOdd ? 1 : 0),
        );
        final header = ByteData.sublistView(output);
        output.setAll(0, ascii.encode('RIFF'));
        header.setUint32(4, output.length - 8, Endian.little);
        output.setAll(8, ascii.encode('WAVEfmt '));
        header.setUint32(16, format.length, Endian.little);
        output.setAll(20, format);
        final dataOffset = headerLength - 8;
        output.setAll(dataOffset, ascii.encode('data'));
        header.setUint32(dataOffset + 4, length, Endian.little);
        output.setAll(headerLength, bytes.sublist(start, start + length));
        return output;
      }
      offset = start + size + (size.isOdd ? 1 : 0);
    }
    throw const FormatException('Incomplete naming WAV');
  }

  /// Strip surrounding brackets/quotes and lowercase a token.
  String _cleanToken(String raw) {
    return raw
        .replaceAll(RegExp(r'^[\[\("\x27]+|[\]\)"\x27]+$'), '')
        .trim()
        .toLowerCase();
  }

  String? _extractEmoji(String text) {
    // Match emoji characters using regex
    final emojiRegex = RegExp(
      r'[\u{1F300}-\u{1F9FF}]|[\u{2600}-\u{26FF}]|[\u{2700}-\u{27BF}]|[\u{1F600}-\u{1F64F}]|[\u{1F680}-\u{1F6FF}]|[\u{1F1E0}-\u{1F1FF}]',
      unicode: true,
    );
    final match = emojiRegex.firstMatch(text);
    return match?.group(0);
  }

  String _cleanTitle(String title) {
    // Remove quotes, trim, and limit length
    return title
        .replaceAll(RegExp(r'^["\x27]+|["\x27]+$'), '')
        .replaceAll('\n', ' ')
        .trim();
  }
}

/// Retire the signal listener only after transport and cost settlement join.
class _TitleCancellation {
  _TitleCancellation(Future<void>? signal) {
    signal?.then((_) {
      if (!_finished) token.cancel();
    });
  }

  final token = CancelToken();
  bool _finished = false;

  void finish() => _finished = true;

  void requireActive() {
    if (token.isCancelled) {
      const error = AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
      AppLogger.instance.event(
        LogEvents.chatTitleGenerationDegraded,
        fields: {
          'phase': LogValue.token('admission_cancelled'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(error.errorCode),
        },
      );
      throw error;
    }
  }
}

final titleGenerationServiceProvider = Provider<TitleGenerationService>((ref) {
  return TitleGenerationService(ref);
});
