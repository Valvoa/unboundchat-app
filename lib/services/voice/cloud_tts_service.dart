// SPDX-License-Identifier: MIT
import '../privacy/ai_transfer_consent_scope.dart';
import '../privacy/ai_transfer_client_admission.dart';
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../privacy/ai_transfer_consent_provider.dart';
import '../../core/utils/app_directories.dart';
import '../../core/utils/log_ref.dart';

import '../../features/models/data/repositories/model_repository.dart';
import '../analytics/engagement_analytics_service.dart';
import '../cost/generation_cost_recorder.dart';
import '../helpers/helper_model_notifier.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../privacy/privacy_settings_provider.dart';
import '../subscription/subscription_providers.dart';
import 'tts_audio_cache.dart';
import 'text_to_speech_service.dart';
import 'voice_providers.dart';

part 'cloud_tts_generation.dart';
part 'cloud_tts_local_speech.dart';

/// Cloud-based TTS service that uses OpenRouter audio-output
/// models (e.g. openai/gpt-audio-mini) with automatic fallback
/// to local device speech.
class CloudTtsService {
  final Ref _ref;
  final LocalDataIdentity _identity;

  final LocalDataWorkAdmissionBarrier _admission;
  CloudTtsGeneration? _current;
  bool _disposed = false;
  _CloudLocalSpeech? _localSpeech;
  Future<void> _localTail = Future<void>.value();

  CloudTtsService(this._ref, this._identity)
    : _admission = _ref.read(localDataWorkAdmissionBarrierProvider) {
    _ref.onDispose(() {
      _disposed = true;
      _current?.cancel();
    });
  }

  bool get isGenerating => _current?.isGenerating ?? false;
  double get progressPercent => _current?.progressPercent ?? 0;

  /// Starts a new owner and preempts the previous request. Provider effects
  /// are serialized by [generateAudio] before the new owner can dispatch.
  CloudTtsGeneration beginGeneration() {
    final previous = _current;
    previous?.cancel();
    final generation = CloudTtsGeneration._(
      this,
      previous?._settled == true ? null : previous,
    );
    _current = generation;
    if (_disposed) generation.cancel();
    return generation;
  }

  /// Generate TTS audio and return the WAV file path.
  ///
  /// Returns null if cloud TTS is unavailable (caller should
  /// fall back to device TTS via [speakWithLocalTts]).
  /// Updates [isGenerating] and [progressPercent] during
  /// streaming for UI polling.
  /// [onCloudRefused] is called when OpenRouter refused the request (HTTP
  /// 403) while this request is still current.
  Future<String?> generateAudio(
    String text, {
    int? messageId,
    CloudTtsGeneration? generation,
    PrivacyPolicyRequest? privacyPolicy,
    void Function()? onCloudRefused,
  }) async {
    final owner = generation ?? beginGeneration();
    if (!identical(owner._owner, this) || owner._started) {
      throw StateError('Speech generation owner cannot be reused');
    }
    owner._started = true;
    void Function()? removeCloseHook;
    bool current() => _isCurrent(owner);

    try {
      final lease = _admission.acquire(_identity);
      try {
        owner._graph = _admission.captureGeneration(_identity);
        removeCloseHook = _admission.addCloseHook(() {
          owner.cancel();
          return owner.completed;
        });
      } finally {
        lease.release();
      }
      await owner._joinPrevious();
      if (!current()) return null;
      // Cloud completion does not settle an earlier device fallback. Join the
      // actual native Stop, including retained failure debt from an older
      // owner, before dispatching any replacement provider or cache playback.
      final previousLocal = _localSpeech;
      if (previousLocal != null) await _stopLocal(previousLocal);
      if (!current()) return null;
      return await _generateAudio(
        text,
        messageId: messageId,
        owner: owner,
        current: current,
        privacyPolicy: privacyPolicy,
        onCloudRefused: onCloudRefused,
      );
    } on LocalDataWorkAdmissionException catch (error, stackTrace) {
      owner.cancel();
      AppLogger.instance.event(
        LogEvents.uiCloudSpeechGenerateBlocked,
        fields: {'phase': LogValue.token('generation_admission')},
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiCloudSpeechGenerateFailed,
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    } finally {
      await owner._settle();
      removeCloseHook?.call();
    }
  }

  Future<String?> _generateAudio(
    String text, {
    required int? messageId,
    required CloudTtsGeneration owner,
    required bool Function() current,
    required PrivacyPolicyRequest? privacyPolicy,
    required void Function()? onCloudRefused,
  }) async {
    if (text.isEmpty) return null;
    final transferOperation = _ref
        .read(aiTransferConsentServiceProvider)
        ?.beginOperation(expectedIdentity: _identity);

    // Track voice output feature usage
    _ref
        .read(engagementAnalyticsServiceProvider)
        .recordFeatureDetached('voice_output');

    await _ref.read(helperModelSettingsProvider.notifier).waitForLoad();
    if (!current()) return null;
    final settings = _ref.read(helperModelSettingsProvider);

    AppLogger.instance.event(
      LogEvents.uiCloudSpeechGenerateObserved,
      fields: {
        'phase': LogValue.token('called'),
        'enabled': LogValue.flag(settings.audioPlaybackEnabled),
        'hasModel': LogValue.flag(settings.audioPlaybackModelKey != null),
        'textLength': LogValue.count(text.length),
        if (messageId != null)
          'messageRef': LogValue.ref(LogRef.rowId(messageId)),
      },
    );

    if (!settings.audioPlaybackEnabled ||
        settings.audioPlaybackModelKey == null) {
      return null;
    }

    final parts = settings.audioPlaybackModelKey!.split(':');
    if (parts.length < 2 || parts[0] != 'openRouter') {
      return null;
    }

    final modelId = parts.sublist(1).join(':');

    // Check cache first
    if (messageId != null) {
      final cache = _ref.read(ttsAudioCacheProvider);
      final cachedPath = await cache.getCachedPath(messageId, text);
      if (!current()) return null;
      if (cachedPath != null) {
        AppLogger.instance.event(
          LogEvents.uiSpeechCacheObserved,
          fields: {
            'phase': LogValue.token('hit'),
            'messageRef': LogValue.ref(LogRef.rowId(messageId)),
          },
        );
        return cachedPath;
      }
    }

    AppLogger.instance.event(
      LogEvents.uiCloudSpeechGenerateStarted,
      fields: {'modelId': LogValue.token(modelId)},
    );

    // Estimate total PCM bytes from word count for progress %
    // ~2.5 words/sec at 24kHz 16-bit mono = 48000 bytes/sec
    final wordCount = text
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .length;
    const bytesPerSecond = 48000;
    const wordsPerSecond = 2.5;
    final estimatedTotalPcmBytes = (wordCount / wordsPerSecond * bytesPerSecond)
        .round();

    try {
      final PrivacyPolicyRequest policy =
          privacyPolicy ??
          await Future.any<PrivacyPolicyRequest>([
            waitForPrivacyPolicy(
              settings: _ref.read(privacySettingsProvider.notifier),
              readProDecision: () => _ref.read(entitlementAccessProvider).pro,
              ownerIsCurrent: current,
            ),
            owner._cancelToken.whenCancel.then(
              (_) => throw const _CloudTtsCancelled(),
            ),
          ]);
      policy.requireCurrent();
      final retentionQualified =
          policy.zdrEnabled &&
          _ref
              .read(allModelsProvider)
              .any(
                (model) =>
                    model.provider == ApiProviderType.openRouter &&
                    model.id == modelId &&
                    model.supportsZdr,
              );
      policy.requireRecipient(zeroRetentionQualified: retentionQualified);
      // Model lookup is read-only: Stop can settle the owner immediately,
      // and Future.any still observes any late lookup rejection.
      final service = await Future.any([
        _ref.read(asyncOpenRouterServiceProvider.future),
        owner._cancelToken.whenCancel.then(
          (_) => throw const _CloudTtsCancelled(),
        ),
      ]);
      if (!current()) return null;
      if (service == null) {
        AppLogger.instance.event(
          LogEvents.uiCloudSpeechGenerateBlocked,
          fields: {'phase': LogValue.token('service_unavailable')},
        );
        return null;
      }

      policy.requireRecipient(
        zeroRetentionQualified: retentionQualified && !service.isFreeTier,
      );

      final audioBytes = await _ref
          .read(generationCostRecorderProvider)
          .runPaid(
            modelId: modelId,
            service: service,
            free: service.isFreeTier,
            request: (attempt) {
              attempt.checkBeforeDispatch(() {
                if (!current() || !policy.isCurrent) {
                  throw const AiTransferAdmissionException(
                    AiTransferAdmissionFailure.contextChanged,
                  );
                }
                policy.requireRecipient(
                  zeroRetentionQualified:
                      retentionQualified && !service.isFreeTier,
                );
              });
              return service.generateSpeech(
                transferPurpose: AiTransferPurpose.speech,
                transferOperation: transferOperation,
                text: text,
                modelId: modelId,
                zdrEnabled: policy.zdrEnabled,
                requestIsCurrent: () => current() && policy.isCurrent,
                cancelToken: owner._cancelToken,
                onProgress: (receivedPcmBytes) {
                  if (current() && estimatedTotalPcmBytes > 0) {
                    owner._progress =
                        (receivedPcmBytes / estimatedTotalPcmBytes * 100).clamp(
                          0,
                          99,
                        );
                  }
                },
                onGeneration: attempt.capture,
                onRefused: onCloudRefused == null
                    ? null
                    : () {
                        if (current()) onCloudRefused();
                      },
              );
            },
          );
      if (!current()) return null;

      if (audioBytes == null || audioBytes.isEmpty) {
        AppLogger.instance.event(
          LogEvents.uiCloudSpeechGenerateDegraded,
          fields: {
            'modelId': LogValue.token(modelId),
            'phase': LogValue.token('no_audio'),
          },
        );
        return null;
      }

      // Cache if messageId provided, otherwise temp file
      String filePath;
      if (messageId != null) {
        final cache = _ref.read(ttsAudioCacheProvider);
        filePath = await cache.store(messageId, text, audioBytes);
      } else {
        final tempDir = await AppDirectories.getCacheDirectory(
          identity: _identity,
        );
        if (!current()) return null;
        final tempFile = File(
          p.join(
            tempDir.path,
            'cloud_tts_'
            '${DateTime.now().millisecondsSinceEpoch}.wav',
          ),
        );
        await tempFile.writeAsBytes(audioBytes);
        filePath = tempFile.path;
      }
      if (!current()) return null;

      AppLogger.instance.event(
        LogEvents.uiCloudSpeechGenerateOk,
        fields: {
          'modelId': LogValue.token(modelId),
          'audioBytes': LogValue.count(audioBytes.length),
          'cached': LogValue.flag(messageId != null),
        },
      );
      return filePath;
    } on _CloudTtsCancelled {
      AppLogger.instance.event(
        LogEvents.uiCloudSpeechGenerateObserved,
        fields: {'phase': LogValue.token('readonly_wait_cancelled')},
      );
      return null;
    } on AiTransferAdmissionException catch (error, stackTrace) {
      owner.cancel();
      AppLogger.instance.event(
        LogEvents.uiCloudSpeechGenerateBlocked,
        error: error,
        stackTrace: stackTrace,
        fields: {'phase': LogValue.token('policy_refused')},
      );
      return null;
    } catch (e, stackTrace) {
      if (e is DioException && CancelToken.isCancel(e)) {
        AppLogger.instance.event(
          LogEvents.uiCloudSpeechGenerateObserved,
          fields: {'phase': LogValue.token('provider_cancelled')},
        );
        return null;
      }
      AppLogger.instance.event(
        LogEvents.uiCloudSpeechGenerateFailed,
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  bool _isCurrent(CloudTtsGeneration owner) {
    if (_disposed ||
        owner.isCancelled ||
        !identical(owner, _current) ||
        owner._graph == null) {
      return false;
    }
    try {
      _admission.requireGeneration(_identity, owner._graph!);
      return true;
    } on LocalDataWorkAdmissionException catch (error, stackTrace) {
      owner.cancel();
      AppLogger.instance.event(
        LogEvents.uiCloudSpeechGenerateBlocked,
        fields: {'phase': LogValue.token('generation_context_changed')},
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  /// Starts device fallback only for the still-current read-aloud request.
  /// Native starts and stops are serialized, including late start completion.
  Future<void> speakWithLocalTts(
    String text, {
    required CloudTtsGeneration generation,
  }) => _startOwnedLocalSpeech(text, generation);

  /// Stops only this request's device speech; a stale widget cannot stop a
  /// replacement owner's speech.
  Future<void> stopLocalTts({required CloudTtsGeneration generation}) =>
      _stopOwnedLocalSpeech(generation);

  bool isLocalTtsSpeaking({required CloudTtsGeneration generation}) {
    final local = _localSpeech;
    return identical(local?.owner, generation) &&
        generation.isCurrent &&
        local!.service.isSpeaking;
  }

  /// Cancel an in-progress generation.
  void cancelGeneration({CloudTtsGeneration? generation}) {
    final owner = generation ?? _current;
    if (owner != null && identical(owner._owner, this)) owner.cancel();
  }
}

final cloudTtsServiceProvider = Provider<CloudTtsService>((ref) {
  return CloudTtsService(ref, ref.watch(localDataIdentityProvider));
});
