// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/api/openrouter_service.dart'
    show ChatMessage, AiTransferPurpose;
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/core/database/tables.dart' as tables;
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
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

const _marker = 'PRIVATE_AUDIO_SEND_MARKER';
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

final class _MockChatScrollController extends Mock
    implements ChatScrollController {}

final class _MockAppLifecycleService extends Mock
    implements AppLifecycleService {}

final class _MockFilePickerService extends Mock implements FilePickerService {}

final class _PermissiveBudgetNotifier extends BudgetNotifier {
  int releases = 0;
  GenerationAdmissionReservation? admission;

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
    return admission = GenerationAdmissionReservation(
      identity: identity,
      reservationId: 'audio-test-admission',
      release: () => releases++,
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

  @override
  void promoteGenerationAdmission({
    required GenerationAdmissionReservation admission,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    admission.transfer();
  }
}

final class _TranscriptionHelperNotifier extends HelperModelNotifier {
  @override
  HelperModelSettings build() => const HelperModelSettings(
    audioTranscriptionEnabled: true,
    audioTranscriptionModelKey: _transcriptionModelKey,
  );
}

const _transcriptionModelKey = 'openRouter:openai/transcription-test';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    tempRoot = Directory.systemTemp.createTempSync(
      'chat_sender_audio_raw_exception_',
    );
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    tempRoot.deleteSync(recursive: true);
  });

  testWidgets('audio streaming failure uses localized generic feedback', (
    tester,
  ) async {
    final streaming = MockChatStreamingService();
    final transcription = MockOpenRouterService();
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
    _stubTranscription(transcription);
    when(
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
    ).thenThrow(StateError(_marker));

    late ChatSender sender;
    late ProviderContainer container;
    ({String message, SnackBarKind kind})? shown;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...result.overrides,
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

    expect(shown?.message, l10n.aiResponseFailed);
    expect(shown?.message, isNot(contains(_marker)));
    expect(shown?.kind, SnackBarKind.error);
    expect(
      logLines.any(
        (line) => line.contains('event=${LogEvents.chatAudioSendFailed.id}'),
      ),
      isTrue,
    );
    await tester.runAsync(result.db.close);
  });
  for (final emptyTranscription in [false, true]) {
    testWidgets(
      emptyTranscription
          ? 'empty transcription releases admission before streaming'
          : 'audio tear-off hands text and admission to streaming before notification',
      (tester) async {
        final streaming = MockChatStreamingService();
        final transcription = MockOpenRouterService();
        final result = createTestOverrides(
          models: const [_audioModel, _transcriptionModel],
          chatStreamingService: streaming,
        );
        int? conversationId;
        final order = <String>[];
        List<ChatMessage>? request;
        GenerationAdmissionReservation? handedAdmission;
        final budget = _PermissiveBudgetNotifier();
        final chatClient = MockOpenAIService();
        final titleParents = <Object?>[];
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
        _stubTranscription(
          transcription,
          content: emptyTranscription ? '' : 'spoken request',
        );
        when(
          () => streaming.triggerTitleGeneration(
            recipient: (model: _audioModel, client: chatClient),
            conversationId: any(named: 'conversationId'),
            userMessage: any(named: 'userMessage'),
            audioPath: any(named: 'audioPath'),
            parentAdmission: any(named: 'parentAdmission'),
          ),
        ).thenAnswer((invocation) async {
          titleParents.add(invocation.namedArguments[#parentAdmission]);
        });
        when(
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
        ).thenAnswer((invocation) async {
          order.add('stream');
          request = invocation.namedArguments[#messages] as List<ChatMessage>;
          expect(invocation.namedArguments[#userMessage], 'spoken request');
          handedAdmission =
              invocation.namedArguments[#admissionReservation]
                  as GenerationAdmissionReservation;
          expect(handedAdmission, same(budget.admission));
          expect(handedAdmission!.isActive, isTrue);
          return StreamingSession(
              conversationId: invocation.namedArguments[#conversationId] as int,
              assistantMessageId:
                  invocation.namedArguments[#assistantMessageId] as int,
              model: _audioModel,
              localDataIdentity:
                  invocation.namedArguments[#capturedIdentity]
                      as LocalDataIdentity,
              admissionReservation: handedAdmission,
            )
            ..chatClient = chatClient
            ..isComplete = true;
        });

        late ChatSender sender;
        late ProviderContainer container;
        ({String message, SnackBarKind kind})? shown;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ...result.overrides,
              selectedModelProvider.overrideWithValue(_audioModel),
              budgetProvider.overrideWith(() => budget),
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
                  getConversationId: () => conversationId,
                  setConversationId: (id) => conversationId = id,
                  notifyConversationCreated: (id) {
                    expect(id, conversationId);
                    order.add('notify');
                  },
                  attachStreamingObservers: () => order.add('observers'),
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

        final Future<void> Function(
          AppLocalizations,
          String,
          List<PickedAttachment>,
        )
        send = sender.sendAudio;
        await tester.runAsync(() async {
          await send(l10n, audioFile.path, const []);
          final messages = await container
              .read(messageRepositoryProvider)
              .getMessages(conversationId!);
          final user = messages.singleWhere(
            (m) => m.role == tables.MessageRole.user,
          );
          final attachments = await container
              .read(attachmentRepositoryProvider)
              .getAttachmentsForMessage(user.id);
          expect(attachments, hasLength(1));
          expect(attachments.single.type, tables.AttachmentType.audio);
          expect(attachments.single.filePath, audioFile.path);
          expect(
            File(attachments.single.filePath).readAsBytesSync(),
            voiceWav(),
          );
          // Transcription ran under its own saved hold, nested in this send.
          expect(budget.nestedParents.single, same(budget.admission));
          expect(budget.nestedHolds.single, isNot(same(budget.admission)));
          expect(budget.nestedHolds.single.isDispatched, isTrue);
          if (emptyTranscription) {
            expect(shown?.message, l10n.noSpeechDetected);
            expect(order, isEmpty);
            expect(request, isNull);
            expect(budget.releases, 1);
            expect(budget.admission!.isActive, isFalse);
            expect(messages, hasLength(1));
          } else {
            expect(shown, isNull);
            expect(user.content, 'spoken request');
            expect(request!.last.content, 'spoken request');
            expect(request!.expand((m) => m.audioFiles), isEmpty);
            expect(order, ['stream', 'notify', 'observers']);
            expect(messages, hasLength(2));
            expect(budget.releases, 0);
            // The title is a helper of this voice send, not a new send.
            expect(titleParents.single, same(budget.admission));
            expect(handedAdmission!.isActive, isTrue);
            handedAdmission!.release();
            expect(budget.releases, 1);
          }
          // Let the existing delayed transcription reset finish before disposal.
          await Future<void>.delayed(const Duration(milliseconds: 550));
        });
        await tester.runAsync(result.db.close);
      },
    );
  }
}

void _stubTranscription(
  MockOpenRouterService service, {
  String content = 'spoken request',
}) {
  when(() => service.isFreeTier).thenReturn(false);
  when(
    () => service.streamMessage(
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
    return Stream.value(StreamingChunk(content: content, finishReason: 'stop'));
  });
}
