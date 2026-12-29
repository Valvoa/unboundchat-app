// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageStatus;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/domain/voice_send_metadata.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/helpers/helper_model_settings.dart';

import '../../../helpers/fake_agent_runtime_facade.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_provider_overrides.dart';
import '../../../helpers/voice_wav.dart';
import '../../../helpers/silent_error_log_capture.dart';

const _model = UnifiedModel(
  id: 'text-model',
  name: 'Text model',
  provider: ApiProviderType.openAi,
);

class _Scroll extends Mock implements ChatScrollController {}

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Picker extends Mock implements FilePickerService {}

class _Helpers extends HelperModelNotifier {
  _Helpers(this.key);
  final String? key;
  @override
  HelperModelSettings build() => HelperModelSettings(
    audioTranscriptionEnabled: key != null,
    audioTranscriptionModelKey: key,
  );
}

class _Budget extends BudgetNotifier {
  @override
  BudgetSettings build() => BudgetSettings.defaults;
  @override
  Future<bool> shouldBlockSending() async => false;
  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async => GenerationAdmissionReservation(
    identity: identity,
    reservationId: 'attached-audio',
    release: () {},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(
    () => registerFallbackValue(
      PickedAttachment(
        path: 'unused.wav',
        name: 'unused.wav',
        size: 0,
        mimeType: 'audio/wav',
        type: AttachmentType.audio,
      ),
    ),
  );
  for (final route in [RuntimeRoute.v2Plain, RuntimeRoute.v2Agent]) {
    for (final native in [false, true]) {
      final selected = native
          ? const UnifiedModel(
              id: 'native-audio',
              name: 'Native audio model',
              provider: ApiProviderType.openRouter,
              supportsAudio: true,
            )
          : _model;
      for (final helperKey in [
        null,
        'openRouter:test/audio',
        'openAi:whisper',
      ]) {
        final helperEnabled = helperKey != null;
        for (final recorded in [false, if (native && helperEnabled) true]) {
          for (final inputCase in [
            'normal',
            if (helperKey == 'openRouter:test/audio') ...[
              'web-search',
              'private-new',
              'private-existing',
            ],
            if (!recorded &&
                !native &&
                helperKey == 'openRouter:test/audio' &&
                route == RuntimeRoute.v2Plain) ...[
              'five-minutes',
              'too-long',
              'too-large',
              'timeout',
              'no-speech',
              'piece-fails',
            ],
          ]) {
            testWidgets(
              '$inputCase $route WAV transcript as text; helper=$helperKey native=$native recorded=$recorded',
              (tester) async {
                await initTestPreferences();
                final logs = SilentErrorLogCapture()..install();
                addTearDown(logs.clear);
                final parent = Directory('build/audio-lane')
                  ..createSync(recursive: true);
                final root = parent.createTempSync('sender-');
                addTearDown(() => root.delete(recursive: true));
                final file = File('${root.path}/saved.wav')
                  ..writeAsBytesSync(
                    voiceWav(
                      milliseconds: inputCase == 'too-long'
                          ? 601000
                          : ['five-minutes', 'piece-fails'].contains(inputCase)
                          ? 300000
                          : 500,
                    ),
                  );
                if (inputCase == 'too-large') {
                  // Sparse: no real bytes are written past the short WAV.
                  final raf = file.openSync(mode: FileMode.append);
                  raf.truncateSync(30 * 1024 * 1024);
                  raf.closeSync();
                }
                final picked = PickedAttachment(
                  path: file.path,
                  name: 'saved.wav',
                  size: file.lengthSync(),
                  mimeType: 'audio/wav',
                  type: AttachmentType.audio,
                );
                final picker = _Picker();
                when(
                  () => picker.copyToAppStorage(
                    any(),
                    any(),
                    copyOperationId: any(named: 'copyOperationId'),
                  ),
                ).thenAnswer(
                  (_) async => (await file.copy('${root.path}/kept.wav')).path,
                );
                when(
                  () => picker.copyAudioToAppStorage(
                    any(),
                    any(),
                    copyOperationId: any(named: 'copyOperationId'),
                  ),
                ).thenAnswer(
                  (_) async => (await file.copy('${root.path}/kept.wav')).path,
                );
                final setup = createTestOverrides(models: [selected]);
                addTearDown(setup.db.close);
                final conversation = await insertTestConversation(
                  setup.db,
                  modelId: selected.id,
                  providerId: selected.provider.name,
                );
                int? conversationId = inputCase == 'private-new'
                    ? null
                    : conversation.id;
                final facade = FakeAgentRuntimeFacade()..route = route;
                addTearDown(facade.dispose);
                late ProviderContainer container;
                final helper = MockOpenRouterService();
                when(() => helper.isFreeTier).thenReturn(true);
                var requestCount = 0;
                when(
                  () => helper.streamMessage(
                    transferPurpose: any(named: 'transferPurpose'),
                    transferOperation: any(named: 'transferOperation'),
                    requestIsCurrent: any(named: 'requestIsCurrent'),
                    cancelToken: any(named: 'cancelToken'),
                    modelId: any(named: 'modelId'),
                    messages: any(named: 'messages'),
                    temperature: any(named: 'temperature'),
                    maxTokens: any(named: 'maxTokens'),
                    reasoningEffort: any(named: 'reasoningEffort'),
                    zdrEnabled: any(named: 'zdrEnabled'),
                  ),
                ).thenAnswer((_) {
                  requestCount++;
                  if (inputCase == 'web-search') {
                    // Review/dispatch must retain the submitted intent while
                    // the composer changes during helper work.
                    container
                            .read(runtimePlainWebSearchProvider.notifier)
                            .state =
                        false;
                  }
                  if (inputCase == 'timeout') {
                    return Stream.error(TimeoutException('controlled timeout'));
                  }
                  if (inputCase == 'piece-fails' && requestCount == 2) {
                    return Stream.error(StateError('controlled piece refusal'));
                  }
                  return Stream.value(
                    StreamingChunk(
                      content: inputCase == 'no-speech'
                          ? ''
                          : 'Hello from my recording.',
                      finishReason: 'stop',
                    ),
                  );
                });
                late ChatSender sender;
                final feedback = <String>[];
                await tester.pumpWidget(
                  ProviderScope(
                    overrides: [
                      ...setup.overrides,
                      selectedModelProvider.overrideWithValue(selected),
                      budgetProvider.overrideWith(_Budget.new),
                      helperModelSettingsProvider.overrideWith(
                        () => _Helpers(helperKey),
                      ),
                      asyncOpenRouterServiceProvider.overrideWithValue(
                        AsyncData(helper),
                      ),
                      agentRuntimeFacadeProvider.overrideWithValue(facade),
                    ],
                    child: Consumer(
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
                          scroll: _Scroll(),
                          lifecycle: _Lifecycle(),
                          filePicker: picker,
                          getConversationId: () => conversationId,
                          setConversationId: (id) => conversationId = id,
                          notifyConversationCreated: (_) {},
                          attachStreamingObservers: () {},
                          isMounted: () => true,
                          showSnackBar:
                              ({
                                required String message,
                                SnackBarKind kind = SnackBarKind.neutral,
                                String? actionLabel,
                                VoidCallback? onAction,
                              }) => feedback.add(message),
                        );
                        return const SizedBox.shrink();
                      },
                    ),
                  ),
                );
                final privateCase = inputCase.startsWith('private-');
                if (inputCase == 'private-existing') {
                  await tester.runAsync(
                    () => container
                        .read(conversationRepositoryProvider)
                        .updateAgentSettings(
                          conversation.id,
                          jsonEncode(
                            AgentChatSettingsOverride(
                              autonomy: AgentAutonomyMode.fullyAutonomous,
                              privateChat: false,
                            ).toJson(),
                          ),
                        ),
                  );
                }
                AgentChatSettingsOverride? settingsAtSend;
                if (privateCase) {
                  container
                          .read(runtimePendingPrivateChatProvider.notifier)
                          .state =
                      true;
                  container.read(pendingAgentAutonomyProvider.notifier).state =
                      AgentAutonomyMode.askEveryTime;
                  facade.sendResult = (request) async {
                    final row =
                        await (setup.db.select(setup.db.conversations)..where(
                              (t) => t.id.equals(request.conversationId),
                            ))
                            .getSingle();
                    settingsAtSend = AgentChatSettingsOverride.decode(
                      row.agentSettings,
                    );
                    return const RuntimeSendResult(
                      status: RuntimeSendStatus.started,
                    );
                  };
                }
                if (inputCase == 'web-search') {
                  container.read(runtimePlainWebSearchProvider.notifier).state =
                      true;
                }
                final accepted = await tester.runAsync(
                  () => recorded
                      ? sender.sendAudio(AppLocalizationsEn(), file.path, [])
                      : sender.sendText(
                          AppLocalizationsEn(),
                          'Please summarize this.',
                          [picked],
                          onAccepted: (_) {
                            if (helperKey == 'openRouter:test/audio' &&
                                !native) {
                              throw StateError(
                                'synthetic composer callback failure',
                              );
                            }
                          },
                        ),
                );
                if (inputCase == 'piece-fails') {
                  expect(requestCount, 2);
                  final messages = await tester.runAsync(
                    () => setup.db.select(setup.db.messages).get(),
                  );
                  expect(
                    messages!.single.content,
                    isNot(contains('Hello from my recording.')),
                  );
                }
                if (inputCase == 'too-long') {
                  expect(
                    logs.lines,
                    contains(
                      allOf(
                        contains('event=chat.audio_send.blocked'),
                        contains('phase=duration_limit'),
                        contains('durationSeconds=601'),
                        contains('limitSeconds=600'),
                        contains('errorCode=attachment_metadata_invalid'),
                        contains('errorRuntimeType=ArgumentError'),
                      ),
                    ),
                  );
                  expect(accepted, isFalse);
                  expect(facade.sends, isEmpty);
                  expect(feedback, [
                    AppLocalizationsEn().audioAttachmentLimitExceeded(600, 25),
                  ]);
                  final rows = await tester.runAsync(
                    () => setup.db.select(setup.db.attachments).get(),
                  );
                  expect(rows, isEmpty);
                  final messages = await tester.runAsync(
                    () => setup.db.select(setup.db.messages).get(),
                  );
                  expect(messages, isEmpty);
                  await tester.pumpWidget(const SizedBox.shrink());
                  return;
                }
                if (inputCase == 'too-large') {
                  expect(accepted, isFalse);
                  expect(requestCount, 0);
                  expect(facade.sends, isEmpty);
                  expect(feedback, [
                    AppLocalizationsEn().audioAttachmentLimitExceeded(600, 25),
                  ]);
                  final messages = await tester.runAsync(
                    () => setup.db.select(setup.db.messages).get(),
                  );
                  expect(messages, isEmpty);
                  await tester.pumpWidget(const SizedBox.shrink());
                  return;
                }
                if (helperEnabled || native) {
                  expect(accepted, isTrue);
                  final transcribed =
                      helperKey == 'openRouter:test/audio' &&
                      ![
                        'timeout',
                        'no-speech',
                        'piece-fails',
                      ].contains(inputCase);
                  if (transcribed) {
                    expect(
                      logs.lines,
                      contains(
                        allOf(
                          contains('event=chat.audio_send.observed'),
                          contains('phase=caption_admitted'),
                          contains('captionCharCount=${recorded ? 0 : 22}'),
                        ),
                      ),
                    );
                    expect(
                      logs.lines.join(),
                      isNot(contains('Please summarize this.')),
                    );
                    expect(facade.sends, hasLength(1));
                    if (privateCase) {
                      expect(settingsAtSend, isNotNull);
                      expect(
                        settingsAtSend!.privateChat,
                        inputCase == 'private-new',
                      );
                      expect(
                        settingsAtSend!.autonomy,
                        inputCase == 'private-new'
                            ? AgentAutonomyMode.askEveryTime
                            : AgentAutonomyMode.fullyAutonomous,
                      );
                      expect(
                        container.read(pendingAgentAutonomyProvider),
                        isNull,
                      );
                      if (inputCase == 'private-new') {
                        expect(
                          container.read(runtimePendingPrivateChatProvider),
                          isFalse,
                        );
                      }
                    }
                    if (inputCase == 'web-search') {
                      expect(
                        facade.sends.single.plainWebSearch,
                        route == RuntimeRoute.v2Plain,
                      );
                    }
                    expect(
                      facade.sends.single.text,
                      recorded
                          ? 'Hello from my recording.'
                          : 'Please summarize this.\n\n${List.filled(inputCase == 'five-minutes' ? 5 : 1, 'Hello from my recording.').join('\n')}',
                    );
                    expect(feedback, isEmpty);
                    final message = await tester.runAsync(
                      () => setup.db.select(setup.db.messages).get(),
                    );
                    expect(message!.single.content, facade.sends.single.text);
                  } else {
                    expect(facade.sends, isEmpty);
                    final noSpeech = inputCase == 'no-speech';
                    expect(feedback, [
                      noSpeech
                          ? AppLocalizationsEn().noSpeechDetected
                          : AppLocalizationsEn().voiceNotSentSnack,
                    ]);
                    final messages = await tester.runAsync(
                      () => setup.db.select(setup.db.messages).get(),
                    );
                    expect(messages!.single.status, MessageStatus.failed);
                    expect(
                      voiceSendFailureFromRequestMetadata(
                        messages.single.requestMetadata,
                      ),
                      noSpeech
                          ? VoiceSendFailure.noSpeech
                          : VoiceSendFailure.transcriptionFailed,
                    );
                  }
                  final rows = await tester.runAsync(
                    () => setup.db.select(setup.db.attachments).get(),
                  );
                  expect(rows!.single.type.name, 'audio');
                  expect(
                    File(rows.single.filePath).readAsBytesSync(),
                    file.readAsBytesSync(),
                  );
                  expect(
                    rows.single.fileName,
                    recorded ? startsWith('voice_') : 'saved.wav',
                  );
                } else {
                  expect(accepted, isFalse);
                  expect(facade.sends, isEmpty);
                  expect(feedback, [
                    AppLocalizationsEn().audioTranscriptionNotAvailable,
                  ]);
                }
                await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 550)),
                );
                await tester.pumpWidget(const SizedBox.shrink());
              },
            );
          }
        }
      }
    }
  }
}
