// SPDX-License-Identifier: MIT
import '../../../helpers/free_tier_test_defaults.dart';
import 'dart:async';
import 'package:unboundchat/features/chat/data/providers/draft_provider.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart' show Message;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_streaming_controller.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/fake_agent_runtime_facade.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_provider_overrides.dart';

const _legacyImageModel = UnifiedModel(
  id: 'test/image-generation',
  name: 'Image generation test',
  provider: ApiProviderType.openRouter,
  supportsImageGeneration: true,
  supportsTools: false,
);

class _Scroll extends Mock implements ChatScrollController {}

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Files extends Mock implements FilePickerService {}

class _Background extends Mock implements BackgroundStreamingService {}

class _Budget extends BudgetNotifier {
  static BudgetWarning? warning;

  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  BudgetWarning? getBudgetWarning() => warning;

  @override
  Future<bool> shouldBlockSending() async => false;

  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async => GenerationAdmissionReservation(
    identity: identity,
    reservationId: 'terminal-cleanup-test',
    release: () {},
  );
}

// Keep the real retry staging; replace only the streaming handoff.
class _Streaming extends ChatStreamingService {
  _Streaming(super.ref, this.failure);
  final Object? failure;
  int starts = 0;
  final entered = Completer<void>();
  final stop = Completer<void>();
  bool? requestedWebSearch;
  StreamingSession? result;
  Completer<void>? holdStart;
  Object? cancelError;
  bool realStart = false;

  @override
  Future<void> cancelSession(int conversationId) async {
    if (realStart) return super.cancelSession(conversationId);
    if (!stop.isCompleted) stop.complete();
    if (cancelError != null) throw cancelError!;
  }

  @override
  Future<StreamingSession?> startStreaming({
    required int conversationId,
    required int? assistantMessageId,
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required String userMessage,
    LocalDataIdentity? capturedIdentity,
    AiTransferConsentOperation? transferOperation,
    ModelSettings? settings,
    bool webSearchEnabled = false,
    List<Map<String, dynamic>>? tools,
    int maxToolIterations = 5,
    GenerationAdmissionReservation? admissionReservation,
    Future<Message?> Function()? createAssistantMessage,
    Future<void> Function()? onStreamStarted,
  }) async {
    starts++;
    requestedWebSearch = webSearchEnabled;
    if (!entered.isCompleted) entered.complete();
    await holdStart?.future;
    if (realStart) {
      return result = await super.startStreaming(
        conversationId: conversationId,
        assistantMessageId: assistantMessageId,
        model: model,
        messages: messages,
        userMessage: userMessage,
        capturedIdentity: capturedIdentity,
        transferOperation: transferOperation,
        settings: settings,
        webSearchEnabled: webSearchEnabled,
        tools: tools,
        maxToolIterations: maxToolIterations,
        admissionReservation: admissionReservation,
        createAssistantMessage: createAssistantMessage,
        onStreamStarted: onStreamStarted,
      );
    }
    admissionReservation?.release();
    if (failure is StreamingSession) return failure as StreamingSession;
    if (failure != null) throw failure!;
    return result;
  }
}

void main() {
  final logLines = <String>[];
  setUp(() {
    logLines.clear();
    AppLogger.instance.installSessionSink(logLines.add);
  });
  tearDown(() => AppLogger.instance.clearSessionSink());

  for (final screen in [false, true]) {
    for (final scenario in [
      (name: 'send null session', retry: false, error: null, budget: false),
      (
        name: 'send StateError',
        retry: false,
        error: StateError('private marker'),
        budget: false,
      ),
      (
        name: 'retry budget exception',
        retry: true,
        error: const BudgetExceededException('not localized UI copy'),
        budget: true,
      ),
      (
        name: 'retry budget pending',
        retry: true,
        error: const BudgetExceededException('not localized UI copy'),
        budget: true,
      ),
      (
        name: 'retry StateError',
        retry: true,
        error: StateError('test'),
        budget: false,
      ),
      (name: 'retry null session', retry: true, error: null, budget: false),
      (name: 'retry web entitled', retry: true, error: null, budget: false),
      (name: 'retry web not-entitled', retry: true, error: null, budget: false),
      for (final reason in StreamingStartFailure.values)
        for (final retry in [false, true])
          (
            name: '${retry ? 'retry' : 'send'} failed complete ${reason.name}',
            retry: retry,
            error:
                StreamingSession(
                    conversationId: 1,
                    assistantMessageId: 2,
                    model: _legacyImageModel,
                  )
                  ..startFailure = reason
                  ..isComplete = true
                  ..updateStatus(StreamingStatus.failed),
            budget: false,
          ),
      for (final retry in [false, true])
        (
          name: 'already completed ${retry ? 'retry' : 'send'}',
          retry: retry,
          error:
              StreamingSession(
                  conversationId: 1,
                  assistantMessageId: 2,
                  model: _legacyImageModel,
                )
                ..isComplete = true
                ..updateStatus(StreamingStatus.completed),
          budget: false,
        ),
      (name: 'cancel init', retry: true, error: null, budget: false),
      (name: 'cancel error', retry: true, error: null, budget: false),
      for (final retry in [false, true])
        for (final status in [
          (name: 'exhausted', value: FreeTierStatus.exhausted()),
          (name: 'unknown', value: FreeTierStatus.unknown()),
          (name: 'admission null', value: FreeTierStatus.zero()),
          (name: 'unavailable', value: FreeTierStatus.unavailable()),
          (name: 'timeout', value: TimeoutException('status timeout')),
          (name: 'exception', value: StateError('status failed')),
        ])
          (
            name: 'free ${status.name} ${retry ? 'retry' : 'send'}',
            retry: retry,
            error: status.value,
            budget: false,
          ),
    ]) {
      if (screen && (!scenario.retry || scenario.name.startsWith('free '))) {
        continue;
      }
      if (!screen && scenario.name.startsWith('cancel')) continue;
      testWidgets(
        '${screen ? 'screen ' : ''}${scenario.name} resets composer and shows feedback',
        (tester) async {
          await initTestPreferences();
          _Budget.warning = scenario.name.contains('budget pending')
              ? const BudgetSpendingUnavailableWarning(
                  pendingReason: BudgetPendingReason.unsettledCost,
                )
              : null;
          final entitled = !scenario.name.contains('not-entitled');
          final free = scenario.name.startsWith('free ');
          final setup = createTestOverrides(
            effectivePro: entitled,
            hasApiKey: !free,
            isFreeTierMode: free,
          );
          final background = _Background();
          when(
            () => background.startStreamingMode(
              modelName: any(named: 'modelName'),
              conversationId: any(named: 'conversationId'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => background.stopStreamingMode(
              showCompletionNotification: any(
                named: 'showCompletionNotification',
              ),
              wasSuccessful: any(named: 'wasSuccessful'),
              conversationId: any(named: 'conversationId'),
              messageId: any(named: 'messageId'),
            ),
          ).thenAnswer((_) async {});
          final conversation = await insertTestConversation(setup.db);
          final runtimeFacade = FakeAgentRuntimeFacade()
            ..route = RuntimeRoute.imageGenerationLegacy;
          addTearDown(runtimeFacade.dispose);
          await insertTestMessage(setup.db, conversationId: conversation.id);
          final failed = await insertTestMessage(
            setup.db,
            conversationId: conversation.id,
            role: MessageRole.assistant,
            status: MessageStatus.failed,
          );
          late ChatSender sender;
          late ProviderContainer container;
          late _Streaming streaming;
          final feedback = <String>[];
          var observerAttachments = 0;
          final overrides = [
            ...setup.overrides.where(
              (override) =>
                  override.origin != chatStreamingServiceProvider &&
                  override.origin != selectedModelProvider &&
                  (!free || override.origin != freeTierStatusProvider),
            ),
            selectedModelProvider.overrideWithValue(_legacyImageModel),
            agentRuntimeFacadeProvider.overrideWithValue(runtimeFacade),
            runtimeComposerSkillsProvider.overrideWith(
              (_) => Stream.value(const []),
            ),
            budgetProvider.overrideWith(_Budget.new),
            if (free)
              backgroundStreamingServiceProvider.overrideWithValue(background),
            if (free) ...noSavedFreeTierAgentOverrides(),
            if (free)
              freeTierStatusProvider.overrideWith((_) async {
                if (scenario.error case final FreeTierStatus status) {
                  return status;
                }
                throw scenario.error!;
              }),
            if (free)
              freeTierDeviceIdProvider.overrideWith((_) async => 'test-device'),
            if (free) freeTierAdmissionProvider.overrideWith((_) async => null),
            chatStreamingServiceProvider.overrideWith((ref) {
              streaming = _Streaming(ref, scenario.error)..realStart = free;
              if (scenario.name.startsWith('cancel')) {
                streaming.holdStart = Completer<void>();
                if (scenario.name == 'cancel error') {
                  streaming.cancelError = StateError('cancel failed');
                }
              }
              ref.onDispose(streaming.dispose);
              return streaming;
            }),
            if (screen) ...streamOverrides(),
            if (screen)
              liveConversationProvider(
                conversation.id,
              ).overrideWith((_) => Stream.value(conversation)),
            if (screen)
              messagesProvider(
                conversation.id,
              ).overrideWith((_) => Stream.value([failed])),
          ];
          final probe = Consumer(
            builder: (context, ref, _) {
              container = ProviderScope.containerOf(context, listen: false);
              sender = ChatSender(
                ref: ref,
                container: container,
                scroll: _Scroll(),
                lifecycle: _Lifecycle(),
                filePicker: _Files(),
                getConversationId: () => conversation.id,
                setConversationId: (_) {},
                notifyConversationCreated: (_) {},
                attachStreamingObservers: () => observerAttachments++,
                isMounted: () => true,
                showSnackBar:
                    ({
                      required String message,
                      SnackBarKind kind = SnackBarKind.neutral,
                      String? actionLabel,
                      VoidCallback? onAction,
                    }) => feedback.add(message),
              );
              return screen
                  ? ChatScreen(conversationId: conversation.id)
                  : const SizedBox.shrink();
            },
          );
          await tester.pumpWidget(
            screen
                ? createTestApp(overrides: overrides, child: probe)
                : ProviderScope(
                    retry: (retryCount, error) => null,
                    overrides: overrides,
                    child: probe,
                  ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          final l10n = AppLocalizationsEn();
          if (scenario.name.contains('web')) {
            container.read(webSearchEnabledProvider.notifier).state = true;
          }
          if (screen) {
            tester
                .widget<ChatMessageList>(find.byType(ChatMessageList))
                .onRetryFailedAssistant(failed);
            for (var i = 0; i < 20; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 10)),
              );
              await tester.pump(const Duration(milliseconds: 50));
              if (streaming.entered.isCompleted &&
                  streaming.holdStart != null) {
                tester.widget<ChatInput>(find.byType(ChatInput)).onStop!();
                streaming.holdStart!.complete();
                streaming.holdStart = null;
              }
              if (streaming.entered.isCompleted &&
                  !container
                      .read(chatStreamingControllerProvider)
                      .isStreaming) {
                break;
              }
            }
          } else {
            await tester.runAsync(() async {
              if (scenario.retry) {
                container
                    .read(draftProvider.notifier)
                    .updateDraft(conversation.id.toString(), 'Test message');
              }
              if (scenario.retry) {
                await sender.retryLast(l10n);
              } else {
                await sender.sendText(l10n, 'hello', const []);
              }
            });
          }
          await tester.pump();
          if (!screen && scenario.retry) {
            expect(
              container
                  .read(draftProvider.notifier)
                  .getDraft(conversation.id.toString()),
              scenario.name.startsWith('already completed')
                  ? isEmpty
                  : 'Test message',
            );
          }
          expect(tester.takeException(), isNull);
          expect(streaming.starts, 1);
          expect(
            container.read(chatStreamingControllerProvider).isStreaming,
            isFalse,
          );
          if (scenario.name.contains('web')) {
            expect(streaming.requestedWebSearch, isTrue);
            expect(container.read(webSearchEnabledProvider), isTrue);
          }
          final failure = scenario.error;
          if (free) {
            expect(streaming.result?.isComplete, isTrue);
            expect(streaming.result?.status, StreamingStatus.failed);
            expect(
              streaming.result?.startFailure,
              scenario.name.contains('exhausted')
                  ? StreamingStartFailure.freeTierExhausted
                  : StreamingStartFailure.freeTierUnavailable,
            );
          }
          final expected = scenario.name.contains('free exhausted')
              ? l10n.freeTierExhaustedError
              : scenario.budget
              ? (scenario.name.contains('pending')
                    ? l10n.budgetPendingCostBlocked
                    : l10n.budgetExceeded)
              : failure is StreamingSession
              ? switch (failure.startFailure) {
                  StreamingStartFailure.freeTierExhausted =>
                    l10n.freeTierExhaustedError,
                  StreamingStartFailure.credentialMissing =>
                    l10n.apiKeyRequired,
                  _ => l10n.failedToSend,
                }
              : l10n.failedToSend;
          if (scenario.name.startsWith('already completed')) {
            if (screen) {
              expect(find.byType(MaterialBanner), findsNothing);
            } else {
              expect(feedback, isEmpty);
              expect(observerAttachments, 1);
            }
          } else if (scenario.name == 'cancel init') {
            expect(find.byType(MaterialBanner), findsNothing);
            expect(streaming.stop.isCompleted, isTrue);
          } else if (screen) {
            expect(
              find.descendant(
                of: find.byWidgetPredicate(
                  (widget) => widget is MaterialBanner || widget is SnackBar,
                ),
                matching: find.text(expected),
              ),
              findsOneWidget,
            );
          } else {
            expect(feedback, [expected]);
          }
          if (scenario.name == 'cancel error') {
            expect(
              logLines.where(
                (line) => line.contains(
                  'event=${LogEvents.chatStreamSubscriptionCancelDegraded.id}',
                ),
              ),
              hasLength(1),
            );
          }
          if (scenario.error is StateError && !free) {
            expect(
              logLines.where(
                (line) => line.contains(
                  'event=${LogEvents.chatSendMessageFailed.id}',
                ),
              ),
              hasLength(1),
            );
            expect(logLines.join(), contains('reason=invalid_state'));
            expect(
              logLines.join(),
              contains('errorCode=operation_invalid_state'),
            );
            expect(logLines.join(), isNot(contains('private marker')));
          }
          await tester.pump(const Duration(milliseconds: 100));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          if (scenario.error is StreamingSession) {
            (scenario.error as StreamingSession).dispose();
          }
          await setup.db.close();
        },
      );
    }
  }
}
