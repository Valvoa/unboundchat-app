// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/identity_pinned_reader.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_transcription_service.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'dart:async';
import 'dart:typed_data';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:unboundchat/services/api/openrouter_service.dart'
    show OpenRouterException, ApiErrorCode;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_transcription.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_file_input.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/transcribe_audio_executor.dart';

import '../../../../../../helpers/voice_wav.dart';

class _SharedService extends Fake implements AudioTranscriptionService {
  Uint8List? bytes;
  String? format;
  String? language;
  @override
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
    expect(ownerIsCurrent!(), isTrue);
    expect(cancelToken, isNotNull);
    this.bytes = bytes;
    this.format = format;
    this.language = language;
    return 'Shared voice service result.';
  }
}

class _Run extends Fake implements AgentRun {
  @override
  int get id => 42;
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
  @override
  final token = AgentRunCancellationToken(runId: 42, syncId: 'audio-test');
}

class _Store extends Fake implements WorkspaceFileStore {
  Uint8List bytes = voiceWav();
  int? reportedSize;
  String mimeType = 'audio/wav';
  int reads = 0;
  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => WorkspaceEntry(
    fileUuid: 'audio',
    path: path,
    kind: WorkspaceEntryKind.file,
    mimeType: mimeType,
    sizeBytes: reportedSize ?? bytes.length,
    revision: 1,
    updatedAt: DateTime.utc(2026),
  );
  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async {
    reads++;
    return bytes;
  }
}

class _Helper implements AudioTranscriber {
  AudioTranscriptionInput? received;
  Future<AudioTranscript> Function(AudioTranscriptionInput)? respond;
  @override
  Future<AudioTranscript> transcribe(AudioTranscriptionInput input) async {
    received = input;
    return respond == null
        ? const AudioTranscript('Please help with my trip.', language: 'en')
        : await respond!(input);
  }
}

class _State extends Fake implements ToolAdapterState {}

class _Kernel extends Fake implements KernelInvoker {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('transcribe_audio calls the shared voice service', () async {
    SharedPreferences.setMockInitialValues({
      'helper_transcription_enabled': true,
      'helper_transcription_model_key': 'openRouter:test/audio',
    });
    final shared = _SharedService();
    final container = ProviderContainer(
      overrides: [
        audioTranscriptionServiceProvider.overrideWith(
          (ref, identity) => shared,
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(helperModelSettingsProvider.notifier).waitForLoad();
    final reader = container.read(
      identityPinnedReaderProvider(const LocalDataIdentity.guest()),
    );
    final store = _Store();
    final executor = TranscribeAudioExecutor(
      name: 'v2_transcribe_audio',
      contexts: InMemoryRuntimeRunContextRegistry()..bind(42, _Turn()),
      files: () => store,
      resolveHelper: (call) => resolveAudioTranscriber(reader, call),
    );
    final result = await executor.execute(
      AgentCapabilityCall(
        run: _Run(),
        name: 'v2_transcribe_audio',
        executionScope: null,
        arguments: {'path': '/chat/speech.wav', 'language': 'hr'},
      ),
    );
    expect(result.data['text'], 'Shared voice service result.');
    expect(shared.bytes, store.bytes);
    expect(shared.format, 'wav');
    expect(shared.language, 'hr');
    expect(result.data.containsKey('language'), isFalse);
  });
  test('audio tool returns speech, language, and measured duration', () async {
    final helper = _Helper();
    final store = _Store();
    final contexts = InMemoryRuntimeRunContextRegistry()..bind(42, _Turn());
    final result =
        await TranscribeAudioExecutor(
          name: 'v2_transcribe_audio',
          contexts: contexts,
          files: () => store,
          resolveHelper: (_) async => helper,
        ).execute(
          AgentCapabilityCall(
            run: _Run(),
            name: 'v2_transcribe_audio',
            executionScope: null,
            arguments: {'path': '/chat/speech.wav', 'language': 'en'},
          ),
        );
    expect(result.hasError, isFalse);
    expect(result.data['text'], 'Please help with my trip.');
    expect(result.data['language'], 'en');
    expect(result.data['duration_seconds'], 0.5);
    expect(helper.received!.language, 'en');
    expect(helper.received!.bytes, store.bytes);
  });
  Future<AgentCapabilityResult> invoke(
    _Store store,
    AudioTranscriber? helper, {
    Duration timeout = const Duration(seconds: 120),
    Future<AudioTranscriber?> Function(AgentCapabilityCall)? resolve,
    String path = '/chat/speech.wav',
  }) =>
      TranscribeAudioExecutor(
        name: 'v2_transcribe_audio',
        files: () => store,
        contexts: InMemoryRuntimeRunContextRegistry()..bind(42, _Turn()),
        resolveHelper: resolve ?? (_) async => helper,
        timeout: timeout,
      ).execute(
        AgentCapabilityCall(
          run: _Run(),
          name: 'v2_transcribe_audio',
          executionScope: null,
          arguments: {'path': path},
        ),
      );

  for (final timedOut in [false, true]) {
    test(
      'typed ${timedOut ? 'timeout' : 'cancellation'} is already reported',
      () async {
        final logs = <String>[];
        final previous = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) logs.add(message);
        };
        addTearDown(() => debugPrint = previous);
        final result = await invoke(
          _Store(),
          null,
          resolve: (_) async {
            if (timedOut) throw TimeoutException('PRIVATE_AUDIO_CONTENT');
            throw const AgentCapabilityCancelledException();
          },
        );
        expect(result.data['error_type'], timedOut ? 'timeout' : 'cancelled');
        final event = timedOut
            ? 'agent.runtime_observation.timed_out'
            : 'agent.runtime_observation.degraded';
        final reports = logs.where((line) => line.contains('event=$event'));
        expect(reports, isNotEmpty);
        expect(
          reports.join('\n'),
          contains('origin=transcribe_audio_executor'),
        );
        expect(reports.join('\n'), isNot(contains('PRIVATE_AUDIO_CONTENT')));
      },
    );
  }

  test('no helper is typed and does not read file contents', () async {
    final store = _Store();
    final result = await invoke(store, null);
    expect(result.data['error_type'], 'no_helper_configured');
    expect(store.reads, 0);
  });
  test('too large is refused before reading bytes or calling helper', () async {
    final store = _Store()..reportedSize = AudioFileInput.maxBytes + 1;
    final helper = _Helper();
    final result = await invoke(store, helper);
    expect(result.data['error_type'], 'too_large');
    expect(store.reads, 0);
    expect(helper.received, isNull);
  });
  test('ten minutes plus one second is refused', () async {
    final store = _Store()..bytes = voiceWav(milliseconds: 601000);
    final helper = _Helper();
    final result = await invoke(store, helper);
    expect(result.data['error_type'], 'too_large');
    expect(helper.received, isNull);
  });
  test('transcribe_audio accepts a five-minute WAV', () async {
    final store = _Store()..bytes = voiceWav(milliseconds: 300000);
    final helper = _Helper();
    final result = await invoke(store, helper);
    expect(result.hasError, isFalse);
    expect(result.data['text'], 'Please help with my trip.');
    expect(result.data['duration_seconds'], 300);
    expect(helper.received!.bytes, store.bytes);
  });
  test('a multi-piece file gets a longer total tool deadline', () async {
    final helper = _Helper()
      ..respond = (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        return const AudioTranscript('Complete.');
      };
    final store = _Store()..bytes = voiceWav(milliseconds: 300000);
    final result = await invoke(
      store,
      helper,
      timeout: const Duration(milliseconds: 40),
    );
    expect(result.data['text'], 'Complete.');
  });
  test('video is unsupported and never reaches the helper', () async {
    final store = _Store()..mimeType = 'video/mp4';
    final helper = _Helper();
    final result = await invoke(store, helper, path: '/chat/video.mp4');
    expect(result.data['error_type'], 'unsupported_format');
    expect(store.reads, 0);
    expect(helper.received, isNull);
  });
  test('provider refusal is typed without leaking its message', () async {
    final helper = _Helper()
      ..respond = (_) async => throw StateError('PRIVATE_PROVIDER_DATA');
    final result = await invoke(_Store(), helper);
    expect(result.data['error_type'], 'provider_failure');
    expect(jsonEncode(result.data), isNot(contains('PRIVATE_PROVIDER_DATA')));
  });
  for (final error in [
    OpenRouterException('fixture timeout', code: ApiErrorCode.timeout),
    OpenRouterException('fixture gateway timeout', statusCode: 504),
    DioException(
      requestOptions: RequestOptions(path: '/fixture'),
      type: DioExceptionType.connectionTimeout,
    ),
    DioException(
      requestOptions: RequestOptions(path: '/fixture'),
      type: DioExceptionType.receiveTimeout,
    ),
    DioException(
      requestOptions: RequestOptions(path: '/fixture'),
      type: DioExceptionType.sendTimeout,
    ),
  ]) {
    test('provider timeout ${error.runtimeType} stays UNKNOWN', () async {
      final helper = _Helper()..respond = (_) async => throw error;
      final result = await invoke(_Store(), helper);
      expect(result.data['error_type'], 'timeout');
      expect(result.data['outcome_unknown'], isTrue);
    });
  }
  test('a file with no speech has a typed no_speech result', () async {
    final helper = _Helper()
      ..respond = (_) async => throw const AudioNoSpeechException();
    final result = await invoke(_Store(), helper);
    expect(result.data['error_type'], 'no_speech');
    expect(result.data.containsKey('text'), isFalse);
  });
  test('helper lookup transport timeout stays UNKNOWN', () async {
    final result = await invoke(
      _Store(),
      null,
      resolve: (_) async {
        throw DioException(
          requestOptions: RequestOptions(path: '/fixture'),
          type: DioExceptionType.receiveTimeout,
        );
      },
    );
    expect(result.data['error_type'], 'timeout');
    expect(result.data['outcome_unknown'], isTrue);
  });
  test('a transport stop caused by a deadline stays UNKNOWN', () async {
    final helper = _Helper()
      ..respond = (input) async {
        input.cancelToken.cancel('audio_timeout');
        throw input.cancelToken.cancelError!;
      };
    final result = await invoke(_Store(), helper);
    expect(result.data['error_type'], 'timeout');
    expect(result.data['outcome_unknown'], isTrue);
  });
  test('transport cancellation has a typed cancelled result', () async {
    final helper = _Helper()
      ..respond = (input) async {
        input.cancelToken.cancel('controlled stop');
        throw input.cancelToken.cancelError!;
      };
    final result = await invoke(_Store(), helper);
    expect(result.data['error_type'], 'cancelled');
  });
  test('other transport errors keep the provider failure result', () async {
    final helper = _Helper()
      ..respond = (_) async {
        throw DioException(
          requestOptions: RequestOptions(path: '/fixture'),
          type: DioExceptionType.connectionError,
        );
      };
    final result = await invoke(_Store(), helper);
    expect(result.data['error_type'], 'provider_failure');
  });
  test('provider consent refusal survives helper lookup', () async {
    final result = await invoke(
      _Store(),
      null,
      resolve: (_) async => throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.permissionRequired,
      ),
    );
    expect(
      result.admissionFailure,
      AiTransferAdmissionFailure.permissionRequired,
    );
    expect(result.data['error_type'], 'consent_required');
  });
  test(
    'timeout joins cancellation and stays UNKNOWN even after late text',
    () async {
      var cancelled = false;
      final helper = _Helper()
        ..respond = (input) async {
          await input.cancelToken.whenCancel;
          cancelled = true;
          return const AudioTranscript('late text must not become success');
        };
      final result = await invoke(
        _Store(),
        helper,
        timeout: const Duration(milliseconds: 5),
      );
      expect(cancelled, isTrue);
      expect(result.data['error_type'], 'timeout');
      expect(result.data['outcome_unknown'], isTrue);
      expect(result.data.containsKey('text'), isFalse);
      final outcome = ToolExecutionOutcome.fromKernel(
        KernelInvocationResult(
          kernelName: 'v2_transcribe_audio',
          result: result,
          purity: AgentCapabilityPurity.pureRead,
          dispatched: true,
        ),
      );
      expect(outcome.outcome, SessionToolOutcome.unknown);
    },
  );
  test('mount chooses its existing read permission', () {
    for (final project in [false, true]) {
      final name = project
          ? 'v2_project_transcribe_audio'
          : 'v2_transcribe_audio';
      final executor = TranscribeAudioExecutor(
        name: name,
        contexts: InMemoryRuntimeRunContextRegistry(),
        files: _Store.new,
        resolveHelper: (_) async => null,
      );
      expect(
        executor.definition.requiredPermissionCategory,
        project
            ? AgentPermissionCategory.projectVaultRead
            : AgentPermissionCategory.workspaceContentRead,
      );
      final context = ToolInvocationContext(
        toolCallId: 'audio-call',
        toolName: 'transcribe_audio',
        rawArguments: '{}',
        arguments: {
          'path': project ? '/project/speech.wav' : '/home/speech.wav',
        },
        turn: _Turn(),
        kernel: _Kernel(),
        state: _State(),
      );
      expect(
        const TranscribeAudioAdapter().preview(context)!.single.kernelName,
        name,
      );
    }
  });
}
