// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../../../core/async/bounded.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/agent_permission.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/app_logger.dart';
import '../../../../logging/log_fields.dart';
import '../../../../file/file_picker_service.dart';
import '../../../../privacy/ai_transfer_client_admission.dart';
import '../../contracts/run_context_registry.dart';
import 'audio_file_input.dart';
import 'audio_transcription.dart';
import 'audio_transcription_plan.dart';

/// Public path and optional language hint, without provider override authority.
const transcribeAudioParameters = <String, dynamic>{
  'type': 'object',
  'additionalProperties': false,
  'properties': {
    'path': {'type': 'string', 'minLength': 1, 'maxLength': 4096},
    'language': {
      'type': 'string',
      'minLength': 2,
      'maxLength': 32,
      'description': 'Optional language hint, for example en or hr.',
    },
  },
  'required': ['path'],
};

/// Reads only through the admitted workspace mount; provider consent is separate.
class TranscribeAudioExecutor implements AgentCapabilityExecutor {
  const TranscribeAudioExecutor({
    required this.name,
    required this.contexts,
    required this.files,
    required this.resolveHelper,
    this.timeout = const Duration(seconds: 120),
    this.readDuration = FilePickerService.audioDuration,
  });
  final String name;
  final RuntimeRunContextRegistry contexts;
  final WorkspaceFileStore Function() files;
  final Future<AudioTranscriber?> Function(AgentCapabilityCall) resolveHelper;
  final Duration timeout;
  final Future<Duration?> Function(Uint8List, String) readDuration;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: name,
    description: 'Transcribe an audio file using the configured helper model.',
    parameters: transcribeAudioParameters,
    requiredPermissionCategory: name == 'v2_project_transcribe_audio'
        ? AgentPermissionCategory.projectVaultRead
        : AgentPermissionCategory.workspaceContentRead,
    // Reading the mount is local, but transcription sends bytes to a paid
    // provider after consent, just like the other provider-backed media tools.
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
  );

  static AgentCapabilityResult _error(String type) => AgentCapabilityResult(
    data: {'error_type': type, if (type == 'timeout') 'outcome_unknown': true},
    error: type,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final cancelToken = CancelToken();
    final settled = Completer<void>();
    if (call.cancellationSignal case final signal?) {
      unawaited(
        Future.any([signal, settled.future]).then((_) {
          if (!settled.isCompleted) cancelToken.cancel('audio_cancelled');
        }),
      );
    }
    Future<Object?>? activeWork;
    final work = Future.sync(() async {
      final preparation = normalizeAudioTimeout(
        () => _prepare(call, cancelToken),
      );
      activeWork = preparation;
      final prepared = await bounded(
        preparation,
        within: timeout,
        onTimeout: LogEvents.chatApiRequestTimedOut,
      );
      if (prepared is AgentCapabilityResult) return prepared;
      final audio = prepared as _PreparedAudio;
      final pieces = AudioTranscriptionPlan.create(
        audio.input.bytes,
        audio.input.format,
        audio.duration,
      ).pieces.length;
      final transcription = _finish(audio);
      activeWork = transcription;
      return bounded(
        transcription,
        within: timeout * pieces,
        onTimeout: LogEvents.chatApiRequestTimedOut,
      );
    });
    final joined = work.then<Object?>(
      (_) => null,
      onError: (Object error) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.agentRuntimeObservationTimedOut
              : LogEvents.agentRuntimeObservationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'transcribe_audio_executor',
            operation: 'execute',
            category: 'agent',
          ),
        );
        return error;
      },
    );
    try {
      return await work;
      // log-hygiene: ignore bounded reports this refusal; admissionFailure and the typed tool result retain it for the runtime.
    } on AiTransferAdmissionException catch (error) {
      return AgentCapabilityResult(
        data: {'error_type': 'consent_required'},
        error: 'Audio provider consent is required.',
        admissionFailure: error.reason,
      );
      // log-hygiene: ignore execute's work.onError reports agentRuntimeObservationDegraded; bounded also reports the failure before rethrowing.
    } on AgentCapabilityCancelledException {
      return _error('cancelled');
      // log-hygiene: ignore execute's work.onError and bounded report the timeout; the joined future is awaited below.
    } on TimeoutException {
      cancelToken.cancel('audio_timeout');
      await activeWork?.then<Object?>(
        (_) => null,
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentRuntimeObservationTimedOut
                : LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'transcribe_audio_executor',
              operation: 'execute',
              category: 'agent',
            ),
          );
          return error;
        },
      );
      await joined;
      return _error('timeout');
    } on WorkspaceException catch (error) {
      // A bounded workspace read can detect growth after the initial stat.
      if (error.errorCode == AppErrorCode.workspaceTooLarge) {
        return _error('too_large');
      }
      rethrow;
    } catch (error) {
      if (error is DioException && CancelToken.isCancel(error)) {
        return _error('cancelled');
      }
      AppLogger.instance.event(
        LogEvents.chatTranscriptionDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
      );
      return _error('provider_failure');
    } finally {
      settled.complete();
    }
  }

  Future<Object> _prepare(
    AgentCapabilityCall call,
    CancelToken cancelToken,
  ) async {
    void check() {
      if (cancelToken.isCancelled) {
        throw const AgentCapabilityCancelledException();
      }
      call.throwIfCancelled();
      call.requireRequestCurrent?.call();
    }

    check();
    final turn = contexts.lookup(call.run.id);
    if (turn == null) return _error('runtime_context_missing');
    final raw = call.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    final language = call.arguments['language'];
    if (path == null ||
        (path.mount == WorkspaceMount.project) !=
            (name == 'v2_project_transcribe_audio') ||
        (language != null &&
            (language is! String ||
                !RegExp(
                  r'^[A-Za-z]{2,8}([_-][A-Za-z0-9]{1,8})*$',
                ).hasMatch(language)))) {
      return _error('invalid_arguments');
    }
    final store = files();
    final before = await store.stat(turn.workspace, path);
    check();
    if (before == null || before.kind != WorkspaceEntryKind.file) {
      return _error('file_not_found');
    }
    final format = AudioFileInput.format(path.display, before.mimeType);
    if (format == null) return _error('unsupported_format');
    if (before.sizeBytes > AudioFileInput.maxBytes) return _error('too_large');
    final helper = await resolveHelper(call);
    check();
    if (helper == null) return _error('no_helper_configured');
    final bytes = await store.readBytes(
      turn.workspace,
      path,
      maxBytes: AudioFileInput.maxBytes,
    );
    check();
    if (bytes.length > AudioFileInput.maxBytes) return _error('too_large');
    final after = await store.stat(turn.workspace, path);
    check();
    if (after == null ||
        before.fileUuid != after.fileUuid ||
        before.revision != after.revision ||
        before.sizeBytes != bytes.length) {
      return _error('file_changed');
    }
    final duration = await readDuration(
      bytes,
      format == '3gp' ? 'audio/3gpp' : 'audio/$format',
    );
    check();
    if (duration == null) return _error('unsupported_format');
    if (duration > AudioFileInput.maxDuration) {
      return _error('too_large');
    }
    return _PreparedAudio(
      helper,
      AudioTranscriptionInput(
        bytes: bytes,
        format: format,
        language: language as String?,
        cancelToken: cancelToken,
        checkCurrent: check,
      ),
      duration,
    );
  }

  Future<AgentCapabilityResult> _finish(_PreparedAudio audio) async {
    final AudioTranscript transcript;
    try {
      transcript = await normalizeAudioTimeout(
        () => audio.helper.transcribe(audio.input),
      );
    } on AudioNoSpeechException {
      AppLogger.instance.event(
        LogEvents.chatTranscriptionDegraded,
        fields: {'phase': LogValue.token('no_speech')},
      );
      return _error('no_speech');
    }
    audio.input.checkCurrent();
    if (transcript.text.trim().isEmpty) return _error('provider_failure');
    return AgentCapabilityResult.ok({
      'text': transcript.text,
      if (transcript.language != null) 'language': transcript.language,
      'duration_seconds': audio.duration.inMicroseconds / 1000000,
    });
  }
}

class _PreparedAudio {
  const _PreparedAudio(this.helper, this.input, this.duration);
  final AudioTranscriber helper;
  final AudioTranscriptionInput input;
  final Duration duration;
}
