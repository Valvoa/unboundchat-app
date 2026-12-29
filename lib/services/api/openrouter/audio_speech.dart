// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../core/errors/exceptions.dart';
import '../../privacy/ai_transfer_client_admission.dart';
import '../../privacy/ai_transfer_consent_scope.dart';
import '../../../features/chat/domain/ai_safety_policy.dart';
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnosis.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../api_logging_interceptor.dart';
import '../sse/sse_decoder.dart';
import '../streaming_chunk.dart';
import 'openrouter_errors.dart';
import 'openrouter_request_builder.dart';

/// Generate speech audio from text via OpenRouter's audio-output models.
///
/// Audio output uses streaming SSE (required by OpenRouter); base64
/// PCM-16 chunks arrive over the wire and are accumulated, decoded, and
/// wrapped in a 44-byte RIFF/WAV header so standard audio players can
/// play the result. Returns the WAV bytes, or `null` if the call fails
/// or no audio data is received.
///
/// Lives in `lib/services/api/openrouter/audio_speech.dart` so the TTS
/// SSE loop is isolated from the chat-completion streaming machinery in
/// `openrouter_client.dart`. The two share the same Dio instance (passed
/// as a parameter) but no other state.
///
/// [onRefused] is called once when OpenRouter answers the request with
/// HTTP 403. It is derived from the status code alone; the result is still
/// `null`.
///
/// See `docs/tool_execution.md` for context on the wider streaming
/// architecture; TTS does NOT participate in the agentic-tool-call loop.
Future<Uint8List?> requestSpeech({
  AiTransferPurpose? transferPurpose,
  AiTransferConsentOperation? transferOperation,
  bool Function()? requestIsCurrent,
  required Dio dio,
  required String text,
  required String modelId,
  String voice = 'alloy',
  bool zdrEnabled = false,
  void Function(int receivedPcmBytes)? onProgress,
  void Function(String? generationId, TokenUsage? usage)? onGeneration,
  void Function()? onRefused,
  CancelToken? cancelToken,
}) async {
  String? generationId;
  TokenUsage? usage;
  bool terminal = false;
  try {
    final body = {
      'model': modelId,
      'modalities': ['text', 'audio'],
      'audio': {'voice': voice, 'format': 'pcm16'},
      'messages': jsonMessagesWithAiSafetyPolicy([
        {'role': 'user', 'content': 'Read the following text aloud:\n\n$text'},
      ]),
      'stream': true,
      if (zdrEnabled)
        'provider': openRouterZdrProviderPreferencesWithRequiredParameters,
    };

    AppLogger.instance.event(
      LogEvents.apiSpeechStreamStarted,
      fields: {
        'provider': LogValue.token('openrouter'),
        'modelId': LogValue.token(modelId),
        'voice': LogValue.token(voice),
        'textLength': LogValue.count(text.length),
      },
    );

    final response = await dio.post<ResponseBody>(
      '/chat/completions',
      data: jsonEncode(body),
      cancelToken: cancelToken,
      options: Options(
        extra: {
          // This boundary owns the terminal outcome, including payment blocks.
          apiCallerRetriesFailureOption: true,
          aiTransferPurposeOption: transferPurpose,
          aiTransferOperationOption: transferOperation,
          aiTransferRequestCurrentOption: ?requestIsCurrent,
        },
        responseType: ResponseType.stream,
        receiveTimeout: const Duration(seconds: 180),
      ),
    );

    AppLogger.instance.event(
      LogEvents.apiSpeechStreamConnectionOk,
      fields: {
        'provider': LogValue.token('openrouter'),
        if (response.statusCode != null)
          'statusCode': LogValue.number(response.statusCode!),
      },
    );

    final stream = response.data!.stream;
    final audioBase64 = StringBuffer();
    int chunkCount = 0;
    int sseEventCount = 0;
    int skippedNoAudio = 0;

    await for (final payload in decodeSseDataPayloads(stream)) {
      final data = payload;
      if (cancelToken?.isCancelled == true) return null;
      if (data == '[DONE]') {
        terminal = true;
        AppLogger.instance.event(
          LogEvents.apiSpeechStreamOk,
          fields: {
            'provider': LogValue.token('openrouter'),
            'phase': LogValue.token('done_received'),
            'eventCount': LogValue.count(sseEventCount),
            'chunkCount': LogValue.count(chunkCount),
            'skippedCount': LogValue.count(skippedNoAudio),
          },
        );
        break;
      }

      sseEventCount++;

      try {
        final json = jsonDecode(data) as Map<String, dynamic>;
        generationId ??= json['id'] as String?;
        final rawUsage = json['usage'];
        if (rawUsage is Map) {
          final promptTokens =
              (rawUsage['prompt_tokens'] as num?)?.toInt() ?? 0;
          final completionTokens =
              (rawUsage['completion_tokens'] as num?)?.toInt() ?? 0;
          usage = TokenUsage(
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            totalTokens:
                (rawUsage['total_tokens'] as num?)?.toInt() ??
                promptTokens + completionTokens,
            cost: (rawUsage['cost'] as num?)?.toDouble(),
          );
        }

        // Preserve billable evidence as soon as it is observed, before a
        // later error, cancellation or truncated audio can end this request.
        onGeneration?.call(generationId, usage);

        // Check for error in the stream.
        if (json.containsKey('error')) {
          AppLogger.instance.event(
            LogEvents.apiProviderFailed,
            fields: {
              'operation': LogValue.token('speech_stream'),
              'provider': LogValue.token('openrouter'),
              'errorCode': LogValue.errorCode(AppErrorCode.providerApiError),
            },
            error: const _TtsStreamError(),
          );
          return null;
        }

        final choices = json['choices'] as List?;
        if (choices == null || choices.isEmpty) {
          if (sseEventCount <= 5) {
            AppLogger.instance.event(
              LogEvents.apiSpeechStreamChunkTrace,
              fields: {
                'provider': LogValue.token('openrouter'),
                'phase': LogValue.token('no_choices'),
                'eventCount': LogValue.count(sseEventCount),
              },
            );
          }
          continue;
        }

        final choice = choices[0] as Map<String, dynamic>;
        final finishReason = choice['finish_reason'];
        if (finishReason != null) {
          if (finishReason != 'stop' && finishReason != 'length') {
            throw const _TtsStreamError();
          }
          terminal = true;
        }
        final delta = choice['delta'] as Map<String, dynamic>?;

        if (delta == null) {
          if (sseEventCount <= 5) {
            AppLogger.instance.event(
              LogEvents.apiSpeechStreamChunkTrace,
              fields: {
                'provider': LogValue.token('openrouter'),
                'phase': LogValue.token('no_delta'),
                'eventCount': LogValue.count(sseEventCount),
              },
            );
          }
          continue;
        }

        final audio = delta['audio'] as Map<String, dynamic>?;
        if (audio == null) {
          skippedNoAudio++;
          if (sseEventCount <= 5) {
            AppLogger.instance.event(
              LogEvents.apiSpeechStreamChunkTrace,
              fields: {
                'provider': LogValue.token('openrouter'),
                'phase': LogValue.token('no_audio'),
                'eventCount': LogValue.count(sseEventCount),
              },
            );
          }
          continue;
        }

        final audioData = audio['data'] as String?;
        if (audioData != null && audioData.isNotEmpty) {
          audioBase64.write(audioData);
          chunkCount++;
          if (chunkCount == 1) {
            AppLogger.instance.event(
              LogEvents.apiSpeechStreamChunkObserved,
              fields: {
                'provider': LogValue.token('openrouter'),
                'phase': LogValue.token('first_audio'),
                'eventCount': LogValue.count(sseEventCount),
                'encodedLength': LogValue.count(audioData.length),
              },
            );
          }
          if (onProgress != null) {
            // Estimate decoded PCM bytes from accumulated base64
            // length (3 decoded bytes per 4 base64 chars).
            final estimatedPcmBytes = (audioBase64.length * 3) ~/ 4;
            onProgress(estimatedPcmBytes);
          }
        }
      } on FormatException {
        // Malformed audio cannot be skipped into a seemingly valid result.
        // A parser error may embed the private payload, so expose only a
        // content-free provider failure while retaining prior cost evidence.
        throw const _TtsStreamError();
      }
    }

    if (cancelToken?.isCancelled == true) return null;
    if (!terminal) throw const _TtsStreamError();

    if (audioBase64.isEmpty) {
      AppLogger.instance.event(
        LogEvents.apiProviderDegraded,
        fields: {
          'operation': LogValue.token('speech_stream'),
          'provider': LogValue.token('openrouter'),
          'modelId': LogValue.token(modelId),
          'phase': LogValue.token('no_audio'),
          'eventCount': LogValue.count(sseEventCount),
          'skippedCount': LogValue.count(skippedNoAudio),
        },
      );
      return null;
    }

    final pcmBytes = base64Decode(audioBase64.toString());

    // Wrap raw PCM16 data in a WAV header so audioplayers can play it.
    // OpenAI audio output is 24kHz mono 16-bit.
    final wavBytes = _wrapPcm16InWav(pcmBytes, sampleRate: 24000, channels: 1);

    AppLogger.instance.event(
      LogEvents.apiSpeechGenerationOk,
      fields: {
        'provider': LogValue.token('openrouter'),
        'modelId': LogValue.token(modelId),
        'audioBytes': LogValue.count(wavBytes.length),
        'pcmBytes': LogValue.count(pcmBytes.length),
        'chunkCount': LogValue.count(chunkCount),
        'eventCount': LogValue.count(sseEventCount),
      },
    );
    return wavBytes;
  } on DioException catch (e) {
    if (e.error is AiTransferAdmissionException) throw e.error!;
    final status = e.response?.statusCode;
    final isTimeout =
        e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.sendTimeout ||
        e.type == DioExceptionType.receiveTimeout;
    final event = switch (e.type) {
      DioExceptionType.cancel => LogEvents.apiSpeechRequestCancelled,
      _ when isTimeout => LogEvents.apiSpeechRequestTimedOut,
      _ when status == 402 => LogEvents.apiProviderBlocked,
      _ when failureIsTimedOut(e) => LogEvents.apiSpeechRequestTimedOut,
      _ => LogEvents.apiProviderFailed,
    };
    FailureDiagnosis? refusal;
    if (e.type == DioExceptionType.badResponse &&
        (status == 401 || status == 403)) {
      // Only a reviewed discriminator from the body can identify a key refusal.
      if (await isOpenRouterStreamKeyRejection(status, e.response?.data)) {
        refusal = providerKeyRejectionDiagnosis;
      } else if (status == 403) {
        refusal = directProviderAccessDeniedDiagnosis;
      }
    }
    AppLogger.instance.event(
      event,
      fields: {
        'operation': LogValue.token('speech_request'),
        'provider': LogValue.token('openrouter'),
        'modelId': LogValue.token(modelId),
        if (status != null) 'statusCode': LogValue.number(status),
        'dioType': LogValue.name(e.type),
        ...failureReasonFields(e, fallbackCode: AppErrorCode.providerApiError),
        if (refusal case final diagnosis?) ...{
          'reason': LogValue.token(diagnosis.reason),
          'errorCode': LogValue.errorCode(diagnosis.code),
        },
      },
      error: e,
    );
    if (status == 403) onRefused?.call();
    return null;
  } catch (e, stackTrace) {
    AppLogger.instance.event(
      LogEvents.apiProviderFailed,
      fields: {
        'operation': LogValue.token('speech_request'),
        'provider': LogValue.token('openrouter'),
        'modelId': LogValue.token(modelId),
        'errorCode': LogValue.errorCode(AppErrorCode.apiUnclassified),
      },
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  } finally {
    onGeneration?.call(generationId, usage);
  }
}

/// Wraps raw PCM16 audio data in a WAV container.
///
/// OpenAI audio output with `format=pcm16` returns raw signed 16-bit
/// little-endian samples. This adds the 44-byte RIFF/WAV header so
/// standard audio players can play it.
Uint8List _wrapPcm16InWav(
  Uint8List pcmData, {
  required int sampleRate,
  int channels = 1,
}) {
  const bitsPerSample = 16;
  final byteRate = sampleRate * channels * (bitsPerSample ~/ 8);
  final blockAlign = channels * (bitsPerSample ~/ 8);
  final dataSize = pcmData.length;
  final fileSize = 36 + dataSize; // total - 8 for RIFF header

  final header = ByteData(44);
  // "RIFF"
  header.setUint8(0, 0x52); // R
  header.setUint8(1, 0x49); // I
  header.setUint8(2, 0x46); // F
  header.setUint8(3, 0x46); // F
  header.setUint32(4, fileSize, Endian.little);
  // "WAVE"
  header.setUint8(8, 0x57); // W
  header.setUint8(9, 0x41); // A
  header.setUint8(10, 0x56); // V
  header.setUint8(11, 0x45); // E
  // "fmt " chunk
  header.setUint8(12, 0x66); // f
  header.setUint8(13, 0x6D); // m
  header.setUint8(14, 0x74); // t
  header.setUint8(15, 0x20); // (space)
  header.setUint32(16, 16, Endian.little); // chunk size
  header.setUint16(20, 1, Endian.little); // PCM format
  header.setUint16(22, channels, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, byteRate, Endian.little);
  header.setUint16(32, blockAlign, Endian.little);
  header.setUint16(34, bitsPerSample, Endian.little);
  // "data" chunk
  header.setUint8(36, 0x64); // d
  header.setUint8(37, 0x61); // a
  header.setUint8(38, 0x74); // t
  header.setUint8(39, 0x61); // a
  header.setUint32(40, dataSize, Endian.little);

  final wav = Uint8List(44 + dataSize);
  wav.setRange(0, 44, header.buffer.asUint8List());
  wav.setRange(44, 44 + dataSize, pcmData);
  return wav;
}

final class _TtsStreamError with LoggableError implements Exception {
  const _TtsStreamError();

  @override
  String get errorCode => AppErrorCode.providerApiError;
}
