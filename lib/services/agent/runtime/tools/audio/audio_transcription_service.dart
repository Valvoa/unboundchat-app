// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/async/bounded.dart';
import '../../../../../core/local_data/identity_pinned_reader.dart';
import '../../../../../features/settings/data/providers/budget_provider.dart';
import '../../../../file/file_picker_service.dart';
import '../../../../../core/local_data/local_data_identity.dart';
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/models/data/repositories/model_repository.dart';
import '../../../../api/openrouter_service.dart';
import '../../../../cost/generation_cost_recorder.dart';
import '../../../../helpers/helper_model_notifier.dart';
import '../../../../logging/app_logger.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/log_fields.dart';
import '../../../../privacy/ai_transfer_client_admission.dart';
import '../../../../privacy/privacy_settings_provider.dart';
import '../../../../subscription/subscription_providers.dart';
import 'audio_transcription.dart';
import 'audio_transcription_plan.dart';
import 'audio_transcription_route.dart';

export 'audio_transcription.dart' show AudioNoSpeechException;

/// The voice-note helper call, shared with the agent's audio tool.
final audioTranscriptionServiceProvider =
    Provider.family<AudioTranscriptionService, LocalDataIdentity>((
      ref,
      identity,
    ) {
      return AudioTranscriptionService(
        ref.read(identityPinnedReaderProvider(identity)),
      );
    });

/// Strict speech instructions used by both chat and the workspace tool.
const audioTranscriptionPrompt =
    'You are a strict speech-to-text engine. Transcribe the attached audio '
    'verbatim.\n\n'
    'Rules:\n'
    '- Output only the transcription text.\n'
    '- Do not summarize, paraphrase, omit, translate, explain, label, or '
    'add timestamps.\n'
    '- Preserve the speaker\'s words in order, including repetitions, '
    'false starts, filler words, and unfinished phrases.\n'
    '- Do not answer the audio or respond conversationally.\n'
    '- If a short segment is inaudible, write [inaudible] for that segment.\n'
    '- If there is no speech, output nothing.';

/// Keeps helper routing, privacy, request settings and paid admission in one place.
class AudioTranscriptionService {
  const AudioTranscriptionService(this.reader);
  final IdentityPinnedReader reader;

  Future<String?> transcribeAudio(
    Uint8List bytes,
    String format, {
    AiTransferConsentOperation? transferOperation,
    GenerationAdmissionReservation? parentAdmission,
    String? language,
    CancelToken? cancelToken,
    void Function()? checkCurrent,
    bool Function()? ownerIsCurrent,
  }) async {
    checkCurrent?.call();
    if (cancelToken?.cancelError case final error?) throw error;
    final settings = reader.read(helperModelSettingsProvider);
    final key = settings.audioTranscriptionModelKey;
    if (!settings.audioTranscriptionEnabled || key == null) return null;
    final helperModel = await _resolveHelperModel(key);
    final route = await AudioTranscriptionRoute.resolve(
      reader,
      key,
      helperModel,
    );
    if (route == null) {
      AppLogger.instance.event(
        LogEvents.chatTranscriptionDegraded,
        fields: {'phase': LogValue.token('transcription_unavailable')},
      );
      return null;
    }
    final modelId = route.modelId;
    final duration = await FilePickerService.audioDuration(
      bytes,
      format == '3gp' ? 'audio/3gpp' : 'audio/$format',
    );
    if (duration == null) return null;
    final plan = AudioTranscriptionPlan.create(bytes, format, duration);
    final requestToken = cancelToken ?? CancelToken();
    bool current() =>
        reader.isCurrent &&
        identical(reader.read(helperModelSettingsProvider), settings) &&
        (ownerIsCurrent?.call() ?? true) &&
        !requestToken.isCancelled;
    final policy = await waitForPrivacyPolicy(
      settings: reader.read(privacySettingsProvider.notifier),
      readProDecision: () => reader.read(entitlementAccessProvider).pro,
      ownerIsCurrent: current,
    );
    if (route.consentAdmission != null &&
        (transferOperation == null ||
            !route.consentAdmission!.service.isOperationCurrent(
              transferOperation,
            ))) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.permissionRequired,
      );
    }
    void check() {
      if (requestToken.cancelError case final error?) throw error;
      checkCurrent?.call();
      policy.requireRecipient(
        zeroRetentionQualified:
            route.provider == ApiProviderType.openRouter &&
            helperModel?.supportsZdr == true &&
            !route.isFreeTier,
      );
      if (!current()) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
    }

    GenerationAdmissionReservation? ownedAdmission;
    try {
      if (plan.pieces.length > 1 &&
          parentAdmission == null &&
          !route.isFreeTier) {
        ownedAdmission = await reader
            .read(budgetProvider.notifier)
            .reserveGenerationAdmission(
              identity: reader.identity,
              provider: route.provider,
              modelId: modelId,
            );
        if (ownedAdmission == null) {
          throw const BudgetExceededException('Audio admission refused');
        }
      }
      final fileAdmission = parentAdmission ?? ownedAdmission;
      final transcripts = <String>[];
      for (final piece in plan.pieces) {
        check();
        final response = StringBuffer();
        String? finishReason;
        Future<void> request() async {
          await reader
              .read(generationCostRecorderProvider)
              .runPaid<void>(
                modelId: modelId,
                provider: route.provider,
                service: route.openRouter,
                free: route.isFreeTier,
                parent: fileAdmission,
                request: (attempt) async {
                  attempt.checkBeforeDispatch(check);
                  await for (final chunk in route.streamMessage(
                    transferOperation: transferOperation,
                    requestIsCurrent: () => current() && policy.isCurrent,
                    cancelToken: requestToken,
                    message: ChatMessage(
                      role: 'user',
                      content:
                          '$audioTranscriptionPrompt${language == null ? '' : '\nLanguage hint: $language.'}',
                      audioFiles: [
                        AudioAttachment(
                          base64Data: base64Encode(piece),
                          format: format,
                        ),
                      ],
                    ),
                    maxTokens: plan.maxTokens,
                    reasoningEffort: helperModel?.supportsReasoning == true
                        ? 'minimal'
                        : null,
                    zdrEnabled: policy.zdrEnabled,
                  )) {
                    attempt.capture(chunk.generationId, chunk.usage);
                    check();
                    if (chunk.content case final content?) {
                      response.write(content);
                    }
                    finishReason = chunk.finishReason ?? finishReason;
                  }
                },
              );
        }

        final work = normalizeAudioTimeout(request);
        final joined = work.then<Object?>(
          (_) => null,
          onError: (Object error) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentRuntimeObservationTimedOut
                  : LogEvents.agentRuntimeObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'audio_transcription_service',
                operation: 'transcribe_audio',
                category: 'agent',
              ),
            );
            return error;
          },
        );
        try {
          await bounded(
            work,
            within: const Duration(seconds: 120),
            onTimeout: LogEvents.chatApiRequestTimedOut,
          );
        } on TimeoutException {
          // Stop the actual stream too, so a late piece cannot start its sibling.
          requestToken.cancel('audio_timeout');
          await joined;
          rethrow;
        }
        check();
        if ({'length', 'max_tokens', 'token_limit'}.contains(finishReason)) {
          AppLogger.instance.event(
            LogEvents.chatTranscriptionDegraded,
            fields: {
              'phase': LogValue.token('output_truncated'),
              'modelId': LogValue.token(modelId),
              'finishReason': LogValue.token(finishReason ?? 'length'),
            },
          );
          return null;
        }
        final text = response.toString().trim();
        // A successful empty piece is silence. A failed piece never reaches
        // this join, so earlier text cannot masquerade as a complete file.
        if (text.isNotEmpty &&
            !RegExp(
              r'^\[?no speech detected\]?[.!]?$',
              caseSensitive: false,
            ).hasMatch(text)) {
          transcripts.add(text);
        }
      }
      if (transcripts.isEmpty) throw const AudioNoSpeechException();
      return transcripts.join('\n');
    } finally {
      ownedAdmission?.release();
    }
  }

  Future<UnifiedModel?> _resolveHelperModel(String key) async {
    UnifiedModel? find() => reader
        .read(allModelsProvider)
        .where((model) => model.uniqueKey == key)
        .firstOrNull;
    final cached = find();
    if (cached != null) return cached;
    if (reader.read(allModelsProvider).isEmpty) {
      await reader.read(modelsNotifierProvider.notifier).fetchModels();
      return find();
    }
    return null;
  }
}

/// Reads the same helper setting and service that chat uses.
Future<AudioTranscriber?> resolveAudioTranscriber(
  IdentityPinnedReader reader,
  AgentCapabilityCall call,
) async {
  call.throwIfCancelled();
  call.requireRequestCurrent?.call();
  await reader.read(helperModelSettingsProvider.notifier).waitForLoad();
  call.throwIfCancelled();
  call.requireRequestCurrent?.call();
  final settings = reader.read(helperModelSettingsProvider);
  if (!settings.audioTranscriptionEnabled ||
      settings.audioTranscriptionModelKey == null) {
    return null;
  }
  return _SharedAudioTranscriber(
    reader.read(audioTranscriptionServiceProvider(reader.identity)),
    call,
  );
}

class _SharedAudioTranscriber implements AudioTranscriber {
  const _SharedAudioTranscriber(this.service, this.call);
  final AudioTranscriptionService service;
  final AgentCapabilityCall call;
  @override
  Future<AudioTranscript> transcribe(AudioTranscriptionInput input) async {
    final text = await service.transcribeAudio(
      input.bytes,
      input.format,
      language: input.language,
      cancelToken: input.cancelToken,
      checkCurrent: input.checkCurrent,
      ownerIsCurrent: () =>
          (call.requestIsCurrent?.call() ?? true) &&
          !(call.isCancelled?.call() ?? false),
      transferOperation: call.transferOperation is AiTransferConsentOperation
          ? call.transferOperation as AiTransferConsentOperation
          : null,
      parentAdmission: call.budgetParent,
    );
    return AudioTranscript(text ?? '');
  }
}
