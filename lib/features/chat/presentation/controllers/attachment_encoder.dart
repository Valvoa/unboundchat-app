// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/api/openrouter_service.dart'
    show AiTransferConsentOperation;
import '../../../../services/agent/runtime/tools/audio/audio_transcription_service.dart'
    show
        audioTranscriptionServiceProvider,
        audioTranscriptionPrompt,
        AudioNoSpeechException;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/identity_pinned_reader.dart';
import '../../../../services/cost/generation_cost_recorder.dart';
import '../../../../services/file/file_picker_service.dart'
    show AttachmentType, PickedAttachment;
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/voice/audio_recorder_providers.dart'
    show audioSpeechValidatorProvider;

import '../../data/providers/chat_attachment_text_extractor_provider.dart';
import '../../../models/data/providers/model_settings_provider.dart';
import '../../../settings/data/providers/budget_provider.dart'
    show BudgetExceededException;
import '../../data/providers/web_search_settings_provider.dart';

export '../../../../services/agent/runtime/tools/audio/audio_transcription_service.dart'
    show AudioNoSpeechException;

/// Pure transformations that turn raw user input (audio bytes,
/// attachments) into request-ready payloads, plus the JSON metadata
/// the transparency popover reads off a user message.
///
/// Stateless helper — owns no UI side effects. Callers (ChatSender)
/// handle snackbars and database writes.
class AttachmentEncoder {
  AttachmentEncoder({required this.ref, required this.container});

  @visibleForTesting
  static const transcriptionPrompt = audioTranscriptionPrompt;

  /// Foreground adapter retained for existing encoder construction.
  final WidgetRef ref;

  /// Stable container used by [buildRequestMetadata] — that path can
  /// fire after widget unmount on mid-send aborts.
  final ProviderContainer container;

  /// Whether captured audio contains enough sound to admit transcription.
  bool hasSpeech(Uint8List bytes, String format) =>
      container.read(audioSpeechValidatorProvider)(bytes, format);

  /// Transcribe audio using the configured helper transcription model.
  /// Returns the transcription text, or null if transcription is
  /// disabled, mis-configured, refused by the budget, or the API call fails.
  ///
  /// The request runs under its own saved budget hold. [parentAdmission] is
  /// the admission of the voice send being transcribed, so that send's own
  /// unknown cost does not refuse its transcription.
  Future<String?> transcribeAudio(
    Uint8List audioBytes,
    String audioFormat, {
    AiTransferConsentOperation? transferOperation,
    GenerationAdmissionReservation? parentAdmission,
    bool validateRecordedSpeech = true,
    LocalDataIdentity? expectedIdentity,
    bool Function()? ownerIsCurrent,
  }) async {
    if (validateRecordedSpeech && !hasSpeech(audioBytes, audioFormat)) {
      return null;
    }
    try {
      final LocalDataIdentity identity =
          expectedIdentity ?? container.read(localDataIdentityProvider);
      final reader = container.read(identityPinnedReaderProvider(identity));
      final transcription = await reader
          .read(audioTranscriptionServiceProvider(identity))
          .transcribeAudio(
            audioBytes,
            audioFormat,
            transferOperation: transferOperation,
            parentAdmission: parentAdmission,
            ownerIsCurrent: () =>
                reader.isCurrent && (ownerIsCurrent?.call() ?? true),
          );

      if (transcription != null &&
          transcription.isNotEmpty &&
          (!validateRecordedSpeech || hasSpeech(audioBytes, audioFormat))) {
        AppLogger.instance.event(
          LogEvents.chatTranscriptionOk,
          fields: {'characterCount': LogValue.count(transcription.length)},
        );
        return transcription;
      }
      AppLogger.instance.event(
        LogEvents.chatTranscriptionDegraded,
        fields: {'phase': LogValue.token('empty')},
      );
      return null;
    } on AudioNoSpeechException {
      rethrow;
    } on TimeoutException {
      rethrow;
    } on BudgetExceededException {
      // The send's budget refused this helper before any audio left.
      AppLogger.instance.event(
        LogEvents.chatTranscriptionDegraded,
        fields: {'phase': LogValue.token('budget_refused')},
      );
      return null;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatTranscriptionFailed,
        fields: {'errorRuntimeType': LogValue.errorType(e)},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return null;
    }
  }

  Future<String> extractInlineText(PickedAttachment attachment) {
    return container
        .read(chatAttachmentTextExtractorProvider)
        .extractInlineText(attachment);
  }

  /// Build the JSON metadata string captured on the user message for
  /// the transparency popover. Stores only safe summaries for prompt
  /// material and attachment contents.
  String buildRequestMetadata({
    required String? systemPrompt,
    required String modelId,
    required String modelKey,
    required bool webSearchEnabled,
    required bool zdrEnabled,
    required List<PickedAttachment> attachments,
  }) {
    final modelSettings = container
        .read(modelSettingsProvider.notifier)
        .getSettings(modelKey);
    final webSearchSettings = container.read(webSearchSettingsProvider);

    // Count attachments by type
    final imageCount = attachments.where((a) => a.isImage).length;
    final documentCount = attachments.where((a) => a.isDocument).length;
    final audioCount = attachments
        .where((a) => a.type == AttachmentType.audio)
        .length;

    final metadata = <String, dynamic>{
      'systemPrompt': _systemPromptMetadata(systemPrompt),
      'modelId': modelId,
      'modelSettings': modelSettings.toJson(),
      if (webSearchEnabled)
        'webSearch': {'enabled': true, ...webSearchSettings.toJson()},
      'zdrEnabled': zdrEnabled,
      'attachments': {
        'images': imageCount,
        'documents': documentCount,
        'audio': audioCount,
      },
    };

    return jsonEncode(metadata);
  }

  Map<String, dynamic> _systemPromptMetadata(String? systemPrompt) {
    final normalized = systemPrompt?.trim();
    final configured = normalized != null && normalized.isNotEmpty;
    return {
      'configured': configured,
      if (configured) 'byteCount': utf8.encode(systemPrompt!).length,
    };
  }
}
