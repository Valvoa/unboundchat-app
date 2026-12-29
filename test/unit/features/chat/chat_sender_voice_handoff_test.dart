// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart'
    show QueryInterceptor, TransactionExecutor, ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageStatus;
import 'package:unboundchat/features/chat/domain/voice_send_metadata.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/api/openrouter_service.dart'
    show AiTransferPurpose;
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/helpers/helper_model_settings.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/voice/audio_recorder_providers.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/voice_wav.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_provider_overrides.dart';
import '../../../helpers/fake_agent_runtime_facade.dart';

const _audioModel = UnifiedModel(
  id: 'gpt-4o-audio',
  name: 'GPT-4o Audio',
  provider: ApiProviderType.openAi,
  supportsAudio: true,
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

/// Models a rollback acknowledgement failure after releasing the real SQLite
/// transaction, so the app sees Drift's explicit uncertain state without leaving
/// an unreleased transaction hanging during deterministic fixture cleanup.
final class _RollbackAcknowledgementFault extends QueryInterceptor {
  bool commitRejected = false;
  bool rollbackAcknowledgementFailed = false;

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    try {
      await inner.send();
    } catch (_) {
      commitRejected = true;
      rethrow;
    }
  }

  @override
  Future<void> rollbackTransaction(TransactionExecutor inner) async {
    await inner.rollback();
    if (commitRejected) {
      rollbackAcknowledgementFailed = true;
      throw StateError('Synthetic rollback acknowledgement failure');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    await initTestPreferences();
    final parent = Directory('build/voice-handoff')
      ..createSync(recursive: true);
    root = parent.createTempSync('case-');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  for (final failure in [
    'silent',
    'short',
    'copy',
    'body',
    'commit',
    'rollback-unknown',
    'none',
    'transcription',
    'timeout',
    'no-speech',
    'runtime-v2',
    'unmounted',
    'account-cutover',
    'generation-cutover',
  ]) {
    testWidgets('$failure: voice acceptance follows durable handoff', (
      tester,
    ) async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final streaming = MockChatStreamingService();
      final transcription = MockOpenRouterService();
      when(() => transcription.isFreeTier).thenReturn(false);
      final result = createTestOverrides(
        models: const [_audioModel, _transcriptionModel],
        chatStreamingService: streaming,
      );
      final rollbackFault = _RollbackAcknowledgementFault();
      final db = failure == 'rollback-unknown'
          ? AppDatabase.forTesting(
              NativeDatabase.memory().interceptWith(rollbackFault),
            )
          : result.db;
      if (!identical(db, result.db)) await result.db.close();
      final conversation = await insertTestConversation(
        db,
        modelId: _audioModel.id,
        providerId: _audioModel.provider.name,
      );
      // Real SQLite faults: body RAISE rejects INSERT immediately; deferred FK
      // allows all body writes but rejects COMMIT. Neither mocks the repository.
      if (failure == 'body') {
        await db.customStatement(
          "CREATE TRIGGER fail_voice_attachment BEFORE INSERT ON attachments BEGIN SELECT RAISE(ABORT, 'synthetic body failure'); END",
        );
      }
      if (failure == 'commit' || failure == 'rollback-unknown') {
        await db.customStatement('PRAGMA foreign_keys = ON');
        await db.customStatement(
          'CREATE TABLE handoff_parent (id INTEGER PRIMARY KEY)',
        );
        await db.customStatement(
          'CREATE TABLE handoff_commit_fault (parent INTEGER REFERENCES handoff_parent(id) DEFERRABLE INITIALLY DEFERRED)',
        );
        await db.customStatement(
          'CREATE TRIGGER defer_voice_failure AFTER INSERT ON attachments BEGIN INSERT INTO handoff_commit_fault VALUES (123); END',
        );
      }
      final rejectedAudio = failure == 'silent' || failure == 'short';
      final originalBytes = voiceWav(
        milliseconds: failure == 'short' ? 100 : 500,
        amplitude: failure == 'silent' ? 0 : 6000,
      );
      final original = File('${root.path}/original.wav')
        ..writeAsBytesSync(originalBytes);
      final picker = _MockFilePickerService();
      String? operationId;
      File? copied;
      var cleanups = 0;
      var bodyCopyComplete = false;
      when(
        () => picker.copyAudioToAppStorage(
          original.path,
          any(),
          copyOperationId: any(named: 'copyOperationId'),
        ),
      ).thenAnswer((invocation) async {
        operationId = invocation.namedArguments[#copyOperationId] as String;
        final directory = Directory('${root.path}/owned/$operationId')
          ..createSync(recursive: true);
        copied = await original.copy('${directory.path}/voice.wav');
        if (failure == 'copy') throw StateError('synthetic copy failure');
        bodyCopyComplete = true;
        return copied!.path;
      });
      when(
        () => picker.deleteMessageAttachments(
          any(),
          copyOperationId: any(named: 'copyOperationId'),
        ),
      ).thenAnswer((invocation) async {
        expect(invocation.namedArguments[#copyOperationId], operationId);
        cleanups++;
        await copied!.parent.delete(recursive: true);
      });
      // A pending helper stream distinguishes acceptance from the full
      // preparation lifetime without sleeps or changing production behavior.
      late StreamController<StreamingChunk> transcriptionStream;
      late Completer<void> transcriptionStarted;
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
        transcriptionStarted.complete();
        return transcriptionStream.stream;
      });
      final budget = _PermissiveBudgetNotifier();
      final runtimeFacade = FakeAgentRuntimeFacade();
      addTearDown(runtimeFacade.dispose);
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
      ).thenAnswer(
        (i) async => StreamingSession(
          conversationId: conversation.id,
          assistantMessageId: i.namedArguments[#assistantMessageId] as int,
          model: _audioModel,
          localDataIdentity:
              i.namedArguments[#capturedIdentity] as LocalDataIdentity,
          admissionReservation:
              i.namedArguments[#admissionReservation]
                  as GenerationAdmissionReservation,
        )..isComplete = true,
      );
      final showComposer = ValueNotifier(true);
      addTearDown(showComposer.dispose);
      late ProviderContainer container;
      late ChatSender sender;
      final feedback = <String>[];
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...result.overrides.where(
              (override) => override.origin != databaseProvider,
            ),
            databaseProvider.overrideWithValue(db),
            selectedModelProvider.overrideWithValue(_audioModel),
            budgetProvider.overrideWith(() => budget),
            helperModelSettingsProvider.overrideWith(
              _TranscriptionHelperNotifier.new,
            ),
            asyncOpenRouterServiceProvider.overrideWithValue(
              AsyncData(transcription),
            ),
            zdrEnabledProvider.overrideWithValue(false),
            agentRuntimeFacadeProvider.overrideWithValue(runtimeFacade),
          ],
          child: ValueListenableBuilder<bool>(
            valueListenable: showComposer,
            builder: (_, visible, _) => visible
                ? Consumer(
                    builder: (context, ref, _) {
                      container = ProviderScope.containerOf(
                        context,
                        listen: false,
                      );
                      sender = ChatSender(
                        ref: ref,
                        container: ProviderScope.containerOf(
                          context,
                          listen: false,
                        ),
                        scroll: _MockChatScrollController(),
                        lifecycle: _MockAppLifecycleService(),
                        filePicker: picker,
                        getConversationId: () => conversation.id,
                        setConversationId: (_) {},
                        notifyConversationCreated: (_) {},
                        attachStreamingObservers: () {},
                        isMounted: () => context.mounted,
                        showSnackBar:
                            ({
                              required String message,
                              SnackBarKind kind = SnackBarKind.neutral,
                              String? actionLabel,
                              VoidCallback? onAction,
                            }) {
                              feedback.add(message);
                            },
                      );
                      return const SizedBox.shrink();
                    },
                  )
                : const SizedBox.shrink(),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(() async {
        transcriptionStream = StreamController<StreamingChunk>();
        transcriptionStarted = Completer<void>();
        if (rejectedAudio) {
          transcriptionStream.add(
            const StreamingChunk(
              content: 'The quick brown fox jumps over the lazy dog.',
              finishReason: 'stop',
            ),
          );
          unawaited(transcriptionStream.close());
        }
        var accepts = 0;
        var finished = false;
        final transcriptionAfterCutover = <TranscriptionState>[];
        final pending = sender
            .sendAudio(
              AppLocalizationsEn(),
              original.path,
              const [],
              onAccepted: (id) {
                expect(id, conversation.id);
                expect(bodyCopyComplete, isTrue);
                expect(copied!.existsSync(), isTrue);
                accepts++;
              },
            )
            .then((value) {
              finished = true;
              return value;
            });
        final shouldAccept =
            failure == 'none' ||
            failure == 'transcription' ||
            failure == 'timeout' ||
            failure == 'no-speech' ||
            failure == 'runtime-v2' ||
            failure == 'unmounted' ||
            failure == 'account-cutover' ||
            failure == 'generation-cutover';
        if (shouldAccept) {
          await transcriptionStarted.future.timeout(const Duration(seconds: 5));
          expect(accepts, 1);
          expect(finished, isFalse);
          final rows = await db.select(db.messages).get();
          expect(rows, hasLength(1));
          expect(await db.select(db.attachments).get(), hasLength(1));
          if (failure == 'unmounted' || failure.endsWith('cutover')) {
            showComposer.value = false;
            await tester.pump();
          }
          if (failure.endsWith('cutover')) {
            container.listen(
              transcriptionStateProvider(conversation.id),
              (_, next) => transcriptionAfterCutover.add(next),
            );
          }
          if (failure == 'generation-cutover') {
            final barrier = container.read(
              localDataWorkAdmissionBarrierProvider,
            );
            await barrier.closeAndWait();
            barrier.open(db.localDataIdentity);
          }
          if (failure == 'account-cutover') {
            container
                .read(localDataIdentityProvider.notifier)
                .setForTesting(
                  LocalDataIdentity.authenticated('audio-other-account'),
                );
            await tester.pump();
          }
          if (failure == 'transcription') {
            transcriptionStream.addError(
              StateError('synthetic helper failure'),
            );
          } else if (failure == 'timeout') {
            transcriptionStream.addError(
              TimeoutException('synthetic helper deadline'),
            );
          } else if (failure == 'no-speech') {
            // A successful empty transcript is silence.
            transcriptionStream.add(
              const StreamingChunk(content: '', finishReason: 'stop'),
            );
          } else {
            transcriptionStream.add(
              StreamingChunk(
                content: 'spoken request',
                finishReason: 'stop',
                // The provider can still return billing evidence after cutover.
                usage: failure == 'generation-cutover'
                    ? const TokenUsage(
                        promptTokens: 10,
                        completionTokens: 2,
                        totalTokens: 12,
                        cost: 0.1,
                      )
                    : null,
              ),
            );
          }
          await transcriptionStream.close();
        }
        expect(await pending, shouldAccept);
        expect(accepts, shouldAccept ? 1 : 0);
        expect(original.readAsBytesSync(), originalBytes);
        final messages = await db.select(db.messages).get();
        final attachments = await db.select(db.attachments).get();
        if (!shouldAccept) {
          expect(messages, isEmpty);
          expect(attachments, isEmpty);
          if (rejectedAudio) {
            expect(cleanups, 0);
            expect(copied, isNull);
            expect(feedback, ['No speech detected.']);
            expect(runtimeFacade.sends, isEmpty);
          } else if (failure == 'rollback-unknown') {
            expect(rollbackFault.commitRejected, isTrue);
            expect(rollbackFault.rollbackAcknowledgementFailed, isTrue);
            expect(cleanups, 0);
            expect(copied!.readAsBytesSync(), originalBytes);
          } else {
            expect(cleanups, 1);
            expect(copied!.existsSync(), isFalse);
          }
          expect(feedback, isNotEmpty);
          transcriptionStream.stream.listen((_) {});
          await transcriptionStream.close();
          expect(budget.nestedHolds, isEmpty);
        } else {
          // Transcription, even a failed one, was sent under its own saved
          // hold, admitted as a helper of this voice send.
          expect(budget.nestedParents.single, same(budget.admission));
          expect(budget.nestedHolds.single.isDispatched, isTrue);
          expect(cleanups, 0);
          expect(copied!.readAsBytesSync(), originalBytes);
          expect(attachments, hasLength(1));
          expect(messages, hasLength(1));
          if (failure.endsWith('cutover')) {
            expect(runtimeFacade.sends, isEmpty);
            expect(messages.single.content, '[Voice message]');
            // A replaced account's row is not rewritten.
            expect(messages.single.status, MessageStatus.sent);
            expect(feedback, isEmpty);
            expect(
              logs.lines,
              contains(contains('event=chat.transcription.failed')),
            );
          } else if (failure == 'transcription' ||
              failure == 'timeout' ||
              failure == 'no-speech') {
            final reason = failure == 'no-speech'
                ? VoiceSendFailure.noSpeech
                : VoiceSendFailure.transcriptionFailed;
            expect(runtimeFacade.sends, isEmpty);
            // The recording stays, but the row says it was not sent.
            expect(messages.single.content, '[Voice message]');
            expect(messages.single.status, MessageStatus.failed);
            expect(
              voiceSendFailureFromRequestMetadata(
                messages.single.requestMetadata,
              ),
              reason,
            );
            expect(feedback, [
              failure == 'no-speech'
                  ? AppLocalizationsEn().noSpeechDetected
                  : AppLocalizationsEn().voiceNotSentSnack,
            ]);
            expect(
              logs.lines,
              contains(
                allOf(
                  contains('event=chat.audio_send.blocked'),
                  contains('phase=voice_not_sent'),
                  contains('reason=${reason.wireName}'),
                  contains('marked=true'),
                ),
              ),
            );
          } else {
            expect(runtimeFacade.sends, hasLength(1));
            expect(
              logs.lines,
              contains(contains('event=chat.audio_send.started')),
            );
            expect(
              logs.lines,
              contains(
                allOf(
                  contains('event=chat.audio_send.ok'),
                  contains('phase=runtime_handoff'),
                  contains('status=started'),
                ),
              ),
            );
            expect(
              runtimeFacade.sends.single.existingUserMessageId,
              messages.single.id,
            );
            expect(
              runtimeFacade.sends.single.attachments.single.mimeType,
              'audio/wav',
            );
            expect(runtimeFacade.sends.single.text, 'spoken request');
            expect(
              runtimeFacade.sends.single.admissionReservation,
              same(budget.admission),
            );
            expect(runtimeFacade.sends.single.adoptExistingUserMessage, isTrue);
            expect(feedback, isEmpty);
          }
          await Future<void>.delayed(const Duration(milliseconds: 550));
          if (failure.endsWith('cutover')) {
            // The old send, including its delayed reset, stays silent.
            expect(transcriptionAfterCutover, isEmpty);
            expect(
              container.read(transcriptionStateProvider(conversation.id)),
              TranscriptionState.transcribing,
            );
          }
        }
        budget.admission?.release();
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await db.close();
    });
  }
}
