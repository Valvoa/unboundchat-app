// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' as tables;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/api/openrouter_service.dart'
    show AiTransferPurpose;
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/helpers/helper_model_settings.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/voice_wav.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_provider_overrides.dart';

const _audioModel = UnifiedModel(
  id: 'gpt-4o-audio',
  name: 'GPT-4o Audio',
  provider: ApiProviderType.openAi,
  supportsAudio: true,
  supportsImageGeneration: true,
);
const _transcriptionModel = UnifiedModel(
  id: 'openai/transcription-test',
  name: 'Transcription test',
  provider: ApiProviderType.openRouter,
  supportsAudio: true,
);
const _transcriptionModelKey = 'openRouter:openai/transcription-test';

final class _MockChatScrollController extends Mock
    implements ChatScrollController {}

final class _MockAppLifecycleService extends Mock
    implements AppLifecycleService {}

final class _MockFilePickerService extends Mock implements FilePickerService {}

/// Reproduces a conversation that disappears mid-send: the assistant
/// placeholder insert returns null while everything else still works.
final class _AssistantPersistenceBlockedRepository
    extends MessageRepositoryImpl {
  _AssistantPersistenceBlockedRepository(super.db);

  @override
  Future<Message?> createMessage({
    required int conversationId,
    required String content,
    required tables.MessageRole role,
    tables.MessageStatus status = tables.MessageStatus.sent,
    String? modelId,
    int? tokenCount,
  }) async {
    if (role == tables.MessageRole.assistant) return null;
    return super.createMessage(
      conversationId: conversationId,
      content: content,
      role: role,
      status: status,
      modelId: modelId,
      tokenCount: tokenCount,
    );
  }
}

final class _PermissiveBudgetNotifier extends BudgetNotifier {
  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  Future<bool> shouldBlockSending() async => false;

  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    return GenerationAdmissionReservation(
      identity: identity,
      reservationId: 'audio-persistence-test-admission',
      release: () {},
    );
  }

  /// Transcription runs as a helper of the voice send: its own hold, admitted
  /// against that send's admission, never merged into it.
  final nestedParents = <GenerationAdmissionReservation>[];
  final nestedHolds = <GenerationAdmissionReservation>[];

  @override
  Future<GenerationAdmissionReservation?> reserveNestedGenerationAdmission({
    required GenerationAdmissionReservation parent,
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    nestedParents.add(parent);
    final hold = GenerationAdmissionReservation(
      identity: identity,
      reservationId: 'helper-${nestedHolds.length}',
      release: () {},
    );
    nestedHolds.add(hold);
    return hold;
  }
}

final class _TranscriptionHelperNotifier extends HelperModelNotifier {
  @override
  HelperModelSettings build() => const HelperModelSettings(
    audioTranscriptionEnabled: true,
    audioTranscriptionModelKey: _transcriptionModelKey,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    tempRoot = Directory.systemTemp.createTempSync(
      'chat_sender_audio_persistence_blocked_',
    );
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    tempRoot.deleteSync(recursive: true);
  });

  testWidgets('blocked assistant persistence shows failure feedback', (
    tester,
  ) async {
    final streaming = MockChatStreamingService();
    final transcription = MockOpenRouterService();
    when(() => transcription.isFreeTier).thenReturn(false);
    final result = createTestOverrides(
      models: const [_audioModel, _transcriptionModel],
      chatStreamingService: streaming,
    );
    final conversation = await insertTestConversation(
      result.db,
      modelId: _audioModel.id,
      providerId: _audioModel.provider.name,
    );
    final audioFile = File('${tempRoot.path}/voice.wav')
      ..writeAsBytesSync(voiceWav());
    final filePicker = _MockFilePickerService();
    when(
      () => filePicker.copyAudioToAppStorage(
        audioFile.path,
        any(),
        copyOperationId: any(named: 'copyOperationId'),
      ),
    ).thenAnswer((_) async => audioFile.path);
    when(
      () => transcription.streamMessage(
        transferPurpose: AiTransferPurpose.transcription,
        transferOperation: any(named: 'transferOperation'),
        requestIsCurrent: any(named: 'requestIsCurrent'),
        cancelToken: any(named: 'cancelToken'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        reasoningEffort: any(named: 'reasoningEffort'),
        topP: any(named: 'topP'),
        topK: any(named: 'topK'),
        minP: any(named: 'minP'),
        topA: any(named: 'topA'),
        frequencyPenalty: any(named: 'frequencyPenalty'),
        presencePenalty: any(named: 'presencePenalty'),
        repetitionPenalty: any(named: 'repetitionPenalty'),
        seed: any(named: 'seed'),
        stopSequences: any(named: 'stopSequences'),
        supportsImageGeneration: any(named: 'supportsImageGeneration'),
        zdrEnabled: any(named: 'zdrEnabled'),
        webSearchEnabled: any(named: 'webSearchEnabled'),
        webSearchSettings: any(named: 'webSearchSettings'),
        tools: any(named: 'tools'),
      ),
    ).thenAnswer((invocation) {
      final current =
          invocation.namedArguments[#requestIsCurrent] as bool Function()?;
      expect(current, isNotNull);
      expect(current!(), isTrue);
      return Stream.value(
        const StreamingChunk(content: 'spoken request', finishReason: 'stop'),
      );
    });

    late ChatSender sender;
    late ProviderContainer container;
    ({String message, SnackBarKind kind})? shown;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...result.overrides,
          messageRepositoryProvider.overrideWith(
            (ref) => _AssistantPersistenceBlockedRepository(result.db),
          ),
          selectedModelProvider.overrideWithValue(_audioModel),
          budgetProvider.overrideWith(_PermissiveBudgetNotifier.new),
          helperModelSettingsProvider.overrideWith(
            _TranscriptionHelperNotifier.new,
          ),
          asyncOpenRouterServiceProvider.overrideWith(
            (_) async => transcription,
          ),
          zdrEnabledProvider.overrideWithValue(false),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context, listen: false);
            sender = ChatSender(
              ref: ref,
              container: container,
              scroll: _MockChatScrollController(),
              lifecycle: _MockAppLifecycleService(),
              filePicker: filePicker,
              getConversationId: () => conversation.id,
              setConversationId: (_) {},
              notifyConversationCreated: (_) {},
              attachStreamingObservers: () {},
              isMounted: () => true,
              showSnackBar:
                  ({
                    required String message,
                    SnackBarKind kind = SnackBarKind.neutral,
                    String? actionLabel,
                    VoidCallback? onAction,
                  }) {
                    shown = (message: message, kind: kind);
                  },
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pump();
    final l10n = AppLocalizationsEn();

    await tester.runAsync(() async {
      await sender.sendAudio(l10n, audioFile.path, const []);
      // Keep the container alive for the existing delayed transcription reset.
      await Future<void>.delayed(const Duration(milliseconds: 550));
    });

    // The composer was already cleared, so the blocked insert must be visible.
    expect(shown?.message, l10n.failedToSend);
    expect(shown?.kind, SnackBarKind.error);
    expect(
      logLines.any(
        (line) =>
            line.contains(
              'event=${LogEvents.chatMessagePersistenceBlocked.id}',
            ) &&
            line.contains('phase=audio_assistant_message'),
      ),
      isTrue,
    );
    verifyNever(
      () => streaming.startStreaming(
        conversationId: any(named: 'conversationId'),
        assistantMessageId: any(named: 'assistantMessageId'),
        model: any(named: 'model'),
        messages: any(named: 'messages'),
        userMessage: any(named: 'userMessage'),
        capturedIdentity: any(named: 'capturedIdentity'),
        settings: any(named: 'settings'),
        webSearchEnabled: any(named: 'webSearchEnabled'),
        tools: any(named: 'tools'),
        maxToolIterations: any(named: 'maxToolIterations'),
        admissionReservation: any(named: 'admissionReservation'),
        onStreamStarted: any(named: 'onStreamStarted'),
      ),
    );
    await tester.runAsync(result.db.close);
  });
}
