// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/database.dart'
    show ConversationsCompanion;
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'dart:async';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/chat/presentation/controllers/hermes_chat_scope.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_command_help_sheet.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/hermes/hermes_command_catalog.dart';
import 'package:unboundchat/features/hermes/hermes_outbox.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart'
    show HermesMessengerException, HermesMessengerFailure;
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart'
    show hermesCachedManagementTopologyProvider;
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageRole;
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart'
    show SearchNavigationTarget;
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/hermes_native_controls_fixture.dart'
    show FakeConversations;
import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

Finder _field() => find.byKey(const ValueKey('hermes-text-field'));

Finder _ownAnswer() => find.byKey(const ValueKey('hermes-prompt-own-answer'));

Finder _sendOwnAnswer() => find.byKey(const ValueKey('hermes-prompt-own-send'));

Future<void> _submitOwnAnswer(WidgetTester tester, String text) async {
  await tester.enterText(_ownAnswer(), text);
  await tester.pump();
  await tester.ensureVisible(_sendOwnAnswer());
  await tester.tap(_sendOwnAnswer());
}

HermesCommandSpec _command(String name) =>
    hermesCommandCatalog.firstWhere((command) => command.name == name);

HermesPrompt _otherPrompt() => HermesPrompt(
  body: 'Choose the next exact action.',
  promptId: 'abcdef.12345678',
  kind: HermesPromptKind.clarify,
  options: const [
    HermesPromptOption(id: 'c0', label: 'Continue'),
    HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
  ],
  state: HermesPromptState.open,
  ownerEvidence: HermesPromptOwnerEvidence.matching,
  selectedOptionId: null,
);

HermesConversationMessage _withOtherPrompt(HermesConversationMessage source) =>
    HermesConversationMessage(
      message: source.message,
      textFormat: source.textFormat,
      reply: source.reply,
      reactions: source.reactions,
      relayBinding: source.relayBinding,
      prompt: _otherPrompt(),
    );

final class _HeldInteractiveMessenger implements HermesInteractiveMessenger {
  int answerCalls = 0;
  int stopCalls = 0;
  final Completer<HermesPromptAnswerActionResult> answer =
      Completer<HermesPromptAnswerActionResult>();
  Completer<HermesLiveStopResult> stop = Completer<HermesLiveStopResult>();

  @override
  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) {
    answerCalls++;
    return answer.future;
  }

  @override
  Future<HermesLiveStopResult> requestLiveStop({required int conversationId}) {
    stopCalls++;
    return stop.future;
  }
}

final _headerActions = find.byKey(const ValueKey('hermes-actions-button'));
final _noticeStop = find.byKey(const ValueKey('hermes-live-stop'));

final class _RecoveringAddressRepository extends FakeConversations {
  Completer<void>? firstRead;
  Completer<void>? freshRead;
  bool resolved = false;
  int reads = 0;

  @override
  Future<HermesConversationResult<HermesConversationAddress>>
  loadConversationAddress(int localConversationId) async {
    await (++reads == 1 ? firstRead : freshRead)?.future;
    return resolved
        ? super.loadConversationAddress(localConversationId)
        : const HermesConversationResult.unknown();
  }
}

Future<void> _openHeaderMenu(WidgetTester tester) async {
  await tester.tap(_headerActions);
  await tester.pumpAndSettle();
}

Future<void> _tapHeaderStop(WidgetTester tester) async {
  await tester.tap(_headerActions);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.text('Stop'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Iterable<String> _headerAddressStarts(List<String> logs) => logs.where(
  (line) =>
      line.contains('event=ui.hermes_chat_action.started') &&
      line.contains('operation=native_stop_address_refresh'),
);

Matcher _headerAddressCorrelation(String start) {
  final id = RegExp(r'\boperationId=(\d+)\b').firstMatch(start)!.group(1)!;
  return matches(RegExp('\\boperationId=$id\\b'));
}

void _expectNoHeaderStopFeedback() {
  expect(find.textContaining('could not complete this action'), findsNothing);
  expect(find.text('Stop requested.'), findsNothing);
  expect(
    find.text('Not confirmed. Check this chat before trying again.'),
    findsNothing,
  );
}

Future<HermesRichTestFixture> _openChatForHeaderStop(
  WidgetTester tester,
  _HeldInteractiveMessenger messenger, {
  required AgentProfile profile,
  FakeConversations? addressRepository,
  FakeConversations? replacementAddressRepository,
  ValueChanged<ValueChanged<HermesInteractiveMessenger>>? bindReplacement,
}) async {
  final fixture = await HermesRichTestFixture.create(tester: tester);
  addTearDown(fixture.dispose);
  const identity = LocalDataIdentity.guest();
  const address = HermesConversationAddress(
    gatewayId: 'rich-gateway',
    rootChannelId: 'rich-channel',
    remoteConversationId: 'thread',
  );
  final repository = (addressRepository ?? FakeConversations())
    ..route = address;
  final coordinator = HermesTransientStatusLeaseCoordinator();
  HermesChatScope scopeFor(HermesInteractiveMessenger interactive) =>
      hermesChatScope(
        fixture.repository,
        fixture.repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: HermesInteractiveMessengerActions(
          identity: identity,
          repository: fixture.repository,
          partition: LocalDataPartitionState.ready(identity),
          partitionAccess: LocalDataPartitionAccess.ready,
          messenger: interactive,
          ownsAuthority: () => true,
        ),
      );
  final overrides = [
    ...hermesRichOverrides(fixture, fixture.repository, fixture.repository),
    cachedAgentProfilesProvider.overrideWithValue({'rich-gateway': profile}),
    hermesNativeControlsRepositoryProvider.overrideWith((ref) {
      if (replacementAddressRepository != null &&
          ref.watch(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
        return replacementAddressRepository;
      }
      return repository;
    }),
    hermesCachedManagementTopologyProvider.overrideWith(
      (_) => Stream.value(
        HermesCachedManagementTopology([
          HermesCachedManagementGateway(
            gatewayId: address.gatewayId,
            availability: HermesManagementGatewayAvailability.available,
            recoveryBlocked: false,
            channels: [
              HermesCachedManagementChannel(
                gatewayId: address.gatewayId,
                channelId: address.rootChannelId,
                displayName: 'Rich chat',
                availability: HermesManagementChannelAvailability.available,
                localConversationId: fixture.conversation.id,
                parent: const HermesCachedManagementParent.root(),
              ),
            ],
          ),
        ]),
      ),
    ),
  ];
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        ...overrides,
        hermesChatScopeProvider.overrideWithValue(scopeFor(messenger)),
      ],
      child: withoutMotion(
        AppCanvas(child: ChatScreen(conversationId: fixture.conversation.id)),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (bindReplacement != null) {
    final container = await _container(tester);
    bindReplacement((interactive) {
      container.updateOverrides([
        ...overrides,
        hermesChatScopeProvider.overrideWithValue(scopeFor(interactive)),
      ]);
    });
  }
  return fixture;
}

const _routedStopRequested = HermesLiveStopResult(
  state: HermesLiveStopState.requested,
  clientActionId: 'routed-stop',
);

Future<
  ({
    _HeldInteractiveMessenger legacy,
    _HeldInteractiveMessenger encrypted,
    ControlledHermesRepository bindings,
    void Function({bool pinConversation}) makeEncryptedReady,
  })
>
_openChatForRoutedStop(WidgetTester tester, {bool holdBindings = false}) async {
  final legacy = _HeldInteractiveMessenger();
  final encrypted = _HeldInteractiveMessenger();
  late ValueChanged<HermesInteractiveMessenger> replaceInteractive;
  final fixture = await _openChatForHeaderStop(
    tester,
    legacy,
    profile: _openClaw,
    bindReplacement: (replace) => replaceInteractive = replace,
  );
  // Only Stop routing reads through this wrapper; the chat keeps its own.
  final bindings = ControlledHermesRepository(
    fixture.repository,
    holdBindings: holdBindings,
  );
  addTearDown(bindings.dispose);
  addTearDown(() {
    if (!legacy.stop.isCompleted) legacy.stop.complete(_routedStopRequested);
    if (!encrypted.stop.isCompleted) {
      encrypted.stop.complete(_routedStopRequested);
    }
  });

  void install(
    HermesInteractiveMessenger? readyEncrypted,
    Set<String> pinnedGateways,
  ) {
    replaceInteractive(
      HermesTransportInteractions(
        readyEncrypted,
        legacy,
        bindings,
        fixture.repository,
        pinnedGateways,
        stopwatch: tester.binding.clock.stopwatch,
      ),
    );
  }

  install(null, const {'encrypted-gateway'});
  await pumpHermesFrames(tester);
  _showWorkingHint(fixture, const Duration(minutes: 1));
  await pumpHermesFrames(tester);
  return (
    legacy: legacy,
    encrypted: encrypted,
    bindings: bindings,
    makeEncryptedReady: ({bool pinConversation = false}) => install(
      encrypted,
      pinConversation ? const {'rich-gateway'} : const {'encrypted-gateway'},
    ),
  );
}

void _showWorkingHint(HermesRichTestFixture fixture, Duration duration) {
  fixture.transientStore.accept(
    HermesTransientStatusActive(
      gatewayId: 'rich-gateway',
      channelId: 'rich-channel',
      kind: HermesTransientStatusKind.working,
      expiresAt: DateTime.now().add(duration),
    ),
  );
}

const _openClaw = AgentProfile(
  engine: AgentEngineKind.openclaw,
  state: AgentProfileState.ready,
  capabilities: AgentCapabilities.openclaw,
);

Future<ProviderContainer> _container(WidgetTester tester) async {
  await tester.pump();
  return ProviderScope.containerOf(
    tester.element(find.byType(ChatScreen)),
    listen: false,
  );
}

void main() {
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  // Scope checks start after both fixture identities saw the disclosure.
  setUpAll(
    () => initTestPreferences(
      values: {
        HermesSimpleModeNoticeStore.storageKey: true,
        localDataPreferenceKey(
          LocalDataIdentity.authenticated('prompt-account-b'),
          HermesSimpleModeNoticeStore.storageKey,
        ): true,
      },
    ),
  );

  for (final failure in [false, true]) {
    testWidgets(
      'Hermes read waits for a painted transcript (failure=$failure)',
      (tester) async {
        final fixture = await HermesRichTestFixture.create();
        final repository = ControlledHermesRepository(fixture.repository);
        addTearDown(repository.dispose);
        addTearDown(fixture.dispose);
        final opening = fixture.conversation.updatedAt.subtract(
          const Duration(days: 1),
        );
        final query = fixture.db.select(fixture.db.conversations)
          ..where((row) => row.id.equals(fixture.conversation.id));
        await (fixture.db.update(fixture.db.conversations)
              ..where((row) => row.id.equals(fixture.conversation.id)))
            .write(ConversationsCompanion(lastReadAt: Value(opening)));
        await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
        await tester.pumpAndSettle();
        expect((await query.getSingle()).lastReadAt, opening);
        repository.emitDelivery(availableDelivery());
        if (failure) {
          repository.emitRichError(StateError('synthetic transcript failure'));
          await pumpHermesFrames(tester);
          expect(find.text("Couldn't load this section"), findsOneWidget);
          expect(
            errorLogs,
            contains(
              allOf(
                contains('event=chat.hermes_transcript.failed'),
                contains('errorType=StateError'),
                contains('errorCode=async_read_failed'),
              ),
            ),
          );
          expect((await query.getSingle()).lastReadAt, opening);
        }
        repository.emitRich(fixture.richMessages);
        await pumpHermesFrames(tester);
        final seenThrough = (await query.getSingle()).lastReadAt;
        expect(seenThrough, fixture.conversation.updatedAt);
        // The activity row can arrive before the corresponding rich snapshot.
        final unseen = fixture.conversation.updatedAt.add(
          const Duration(minutes: 1),
        );
        await (fixture.db.update(fixture.db.conversations)
              ..where((row) => row.id.equals(fixture.conversation.id)))
            .write(ConversationsCompanion(updatedAt: Value(unseen)));
        await pumpHermesFrames(tester);
        expect((await query.getSingle()).lastReadAt, seenThrough);
        await disposeHermesScreen(tester);
      },
    );
  }

  testWidgets('refused prompt admission shows only the card error', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    final repository = ControlledHermesRepository(fixture.repository);
    addTearDown(repository.dispose);
    final messenger = _HeldInteractiveMessenger();
    const identity = LocalDataIdentity.guest();
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: repository,
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: messenger,
      ownsAuthority: () => true,
    );
    final scope = hermesChatScope(
      repository,
      repository,
      fixture.transientStore,
      interactiveMessengerActions: actions,
    );
    await tester.pumpWidget(
      hermesRichApp(fixture, repository, repository, chatScope: scope),
    );
    await tester.pumpAndSettle();
    repository.emitRich([_withOtherPrompt(fixture.richMessages.last)]);
    repository.emitDelivery(availableDelivery());
    await pumpHermesFrames(tester);
    await showNewestHermesMessage(tester);
    await tester.tap(find.text('Continue'));
    await pumpHermesFrames(tester);
    expect(messenger.answerCalls, 0);
    expect(
      find.text('Hermes could not complete this action right now.'),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
    await disposeHermesScreen(tester);
  });

  testWidgets('empty B streams cannot re-own retained A values', (
    tester,
  ) async {
    final first = await HermesRichTestFixture.create();
    final second = await HermesRichTestFixture.create();
    final repositoryA = ControlledHermesRepository(first.repository);
    final repositoryB = ControlledHermesRepository(second.repository);
    addTearDown(repositoryA.dispose);
    addTearDown(repositoryB.dispose);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    final aMessage = richMessageWithContent(
      first.richMessages.singleWhere(
        (entry) => entry.message.id == first.newestMessageId,
      ),
      'PRIVATE A TRANSCRIPT',
    );
    final aDelivery = availableDelivery(
      messages: <int, HermesMessageDelivery>{
        first.failedMessageId: HermesMessageDelivery(
          localMessageId: first.failedMessageId,
          status: HermesMessageDeliveryStatus.notSent,
          canRetry: true,
          canCancel: false,
        ),
      },
    );

    await tester.pumpWidget(hermesRichApp(first, repositoryA, repositoryA));
    await tester.pumpAndSettle();
    repositoryA.emitRich(<HermesConversationMessage>[aMessage]);
    repositoryA.emitDelivery(aDelivery);
    await pumpHermesFrames(tester);
    expect(find.text('PRIVATE A TRANSCRIPT'), findsOneWidget);

    await tester.enterText(_field(), 'Composer stays mounted');
    final container = await _container(tester);
    container.updateOverrides(
      hermesRichOverrides(
        first,
        repositoryB,
        repositoryB,
        statusStore: second.transientStore,
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.text('PRIVATE A TRANSCRIPT'), findsNothing);
    expect(
      find.byKey(ValueKey('hermes-retry-${first.failedMessageId}')),
      findsNothing,
    );
    expect(
      tester.widget<TextField>(_field()).controller!.text,
      'Composer stays mounted',
    );

    await repositoryB.closeRich();
    await repositoryB.closeDelivery();
    await pumpHermesFrames(tester);
    expect(find.text('PRIVATE A TRANSCRIPT'), findsNothing);
    expect(
      find.byKey(ValueKey('hermes-retry-${first.failedMessageId}')),
      findsNothing,
    );
    expect(
      tester.widget<TextField>(_field()).controller!.text,
      'Composer stays mounted',
    );

    repositoryA.emitRich(<HermesConversationMessage>[aMessage]);
    repositoryA.emitDelivery(aDelivery);
    await pumpHermesFrames(tester);
    expect(find.text('PRIVATE A TRANSCRIPT'), findsNothing);
    await disposeHermesScreen(tester);
  });

  testWidgets('empty B streams cannot re-own retained A errors', (
    tester,
  ) async {
    final first = await HermesRichTestFixture.create();
    final second = await HermesRichTestFixture.create();
    final repositoryA = ControlledHermesRepository(first.repository);
    final repositoryB = ControlledHermesRepository(second.repository);
    addTearDown(repositoryA.dispose);
    addTearDown(repositoryB.dispose);
    addTearDown(first.dispose);
    addTearDown(second.dispose);

    await tester.pumpWidget(hermesRichApp(first, repositoryA, repositoryA));
    await tester.pumpAndSettle();
    repositoryA.emitRichError(StateError('private A transcript error'));
    repositoryA.emitDeliveryError(StateError('private A delivery error'));
    await pumpHermesFrames(tester);
    expect(find.text("Couldn't load this section"), findsOneWidget);

    final container = await _container(tester);
    container.updateOverrides(
      hermesRichOverrides(
        first,
        repositoryB,
        repositoryB,
        statusStore: second.transientStore,
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.text("Couldn't load this section"), findsNothing);

    await repositoryB.closeRich();
    await repositoryB.closeDelivery();
    await pumpHermesFrames(tester);
    expect(find.text("Couldn't load this section"), findsNothing);
    await disposeHermesScreen(tester);
  });

  for (final deliveryFailure in [false, true]) {
    testWidgets('transcript survives stream error and scoped retry '
        '(delivery=$deliveryFailure)', (tester) async {
      final fixture = await HermesRichTestFixture.create();
      final repository = ControlledHermesRepository(fixture.repository);
      addTearDown(repository.dispose);
      addTearDown(fixture.dispose);
      await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
      await tester.pumpAndSettle();
      repository.emitRich(fixture.richMessages);
      repository.emitDelivery(availableDelivery());
      await pumpHermesFrames(tester);
      final before = repository.richWindowLimits.length;
      final text = fixture.richMessages.first.message.content;
      expect(find.textContaining(text), findsWidgets);
      if (deliveryFailure) {
        repository.emitDeliveryError(StateError('synthetic delivery failure'));
      } else {
        repository.emitRichError(StateError('synthetic transcript failure'));
      }
      await pumpHermesFrames(tester);
      expect(find.textContaining(text), findsWidgets);
      expect(find.text('Retry'), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await pumpHermesFrames(tester);
      expect(repository.richWindowLimits, hasLength(before + 1));
      expect(repository.retryCalls, 0);
      // Retained data and the error remain visible until a fresh snapshot.
      expect(find.textContaining(text), findsWidgets);
      repository.emitRich(fixture.richMessages);
      repository.emitDelivery(availableDelivery());
      await pumpHermesFrames(tester);
      expect(find.text("Couldn't load this section"), findsNothing);
      expect(find.textContaining(text), findsWidgets);
      expect(
        errorLogs,
        contains(
          contains(
            deliveryFailure
                ? 'event=chat.hermes_delivery.failed'
                : 'event=chat.hermes_transcript.failed',
          ),
        ),
      );
      await disposeHermesScreen(tester);
    });
  }

  testWidgets('rich stream error is owned without a delivery error', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(fixture.repository);
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();

    repository.emitDelivery(availableDelivery());
    repository.emitRichError(StateError('rich only'));
    await pumpHermesFrames(tester);
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=chat.hermes_transcript.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );

    expect(find.text("Couldn't load this section"), findsOneWidget);
    expect(
      tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
      isTrue,
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('delivery stream error is owned without a rich error', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(fixture.repository);
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();

    repository.emitRich(fixture.richMessages);
    repository.emitDeliveryError(StateError('delivery only'));
    await pumpHermesFrames(tester);
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=chat.hermes_delivery.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );

    expect(find.text("Couldn't load this section"), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  testWidgets('B value survives B done even without an active frame', (
    tester,
  ) async {
    final first = await HermesRichTestFixture.create();
    final second = await HermesRichTestFixture.create();
    final repositoryA = ControlledHermesRepository(first.repository);
    final repositoryB = ControlledHermesRepository(second.repository);
    addTearDown(repositoryA.dispose);
    addTearDown(repositoryB.dispose);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    final bMessage = richMessageWithContent(
      second.richMessages.singleWhere(
        (entry) => entry.message.id == second.newestMessageId,
      ),
      'PRIVATE B TRANSCRIPT',
    );

    await tester.pumpWidget(hermesRichApp(first, repositoryA, repositoryA));
    await tester.pumpAndSettle();
    final container = await _container(tester);
    container.updateOverrides(
      hermesRichOverrides(
        first,
        repositoryB,
        repositoryB,
        statusStore: second.transientStore,
      ),
    );
    await pumpHermesFrames(tester);

    repositoryB.emitRich(<HermesConversationMessage>[bMessage]);
    repositoryB.emitDelivery(availableDelivery());
    await repositoryB.closeRich();
    await repositoryB.closeDelivery();
    await pumpHermesFrames(tester);

    expect(find.text('PRIVATE B TRANSCRIPT'), findsOneWidget);
    expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
    await disposeHermesScreen(tester);
  });

  testWidgets(
    'B delivery value survives done and stale A cannot restore Retry',
    (tester) async {
      final first = await HermesRichTestFixture.create();
      final second = await HermesRichTestFixture.create();
      final repositoryA = ControlledHermesRepository(first.repository);
      final repositoryB = ControlledHermesRepository(second.repository);
      addTearDown(repositoryA.dispose);
      addTearDown(repositoryB.dispose);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      await tester.pumpWidget(hermesRichApp(first, repositoryA, repositoryA));
      await tester.pumpAndSettle();
      final container = await _container(tester);
      container.updateOverrides(
        hermesRichOverrides(
          first,
          repositoryB,
          repositoryB,
          statusStore: second.transientStore,
        ),
      );
      await pumpHermesFrames(tester);

      repositoryB.emitRich(second.richMessages);
      repositoryB.emitDelivery(
        availableDelivery(
          messages: <int, HermesMessageDelivery>{
            second.failedMessageId: HermesMessageDelivery(
              localMessageId: second.failedMessageId,
              status: HermesMessageDeliveryStatus.notSent,
              canRetry: true,
              canCancel: false,
            ),
          },
        ),
      );
      await pumpHermesFrames(tester);
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .controller
          .scrollToMessage(
            messageIndex: second.richMessages.indexWhere(
              (entry) => entry.message.id == second.failedMessageId,
            ),
            messageCount: second.richMessages.length,
            duration: Duration.zero,
          );
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('hermes-retry-${second.failedMessageId}')),
        findsOneWidget,
      );
      expect(
        tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
        isTrue,
      );

      repositoryB.emitDelivery(availableDelivery());
      await repositoryB.closeDelivery();
      await pumpHermesFrames(tester);
      repositoryA.emitDelivery(
        availableDelivery(
          messages: <int, HermesMessageDelivery>{
            first.failedMessageId: HermesMessageDelivery(
              localMessageId: first.failedMessageId,
              status: HermesMessageDeliveryStatus.notSent,
              canRetry: true,
              canCancel: false,
            ),
          },
        ),
      );
      await pumpHermesFrames(tester);

      expect(
        find.byKey(ValueKey('hermes-retry-${second.failedMessageId}')),
        findsNothing,
      );
      expect(
        tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
        isTrue,
      );
      await disposeHermesScreen(tester);
    },
  );

  testWidgets('store-first replacement hides A and clears only route channel', (
    tester,
  ) async {
    final first = await HermesRichTestFixture.create();
    final second = await HermesRichTestFixture.create();
    final repositoryB = ControlledHermesRepository(
      second.repository,
      holdBindings: true,
    );
    addTearDown(repositoryB.dispose);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    final coordinator = HermesTransientStatusLeaseCoordinator();
    final ownerA = hermesChatScope(
      first.repository,
      first.repository,
      first.transientStore,
      statusLeaseCoordinator: coordinator,
    );
    final ownerB = hermesChatScope(
      repositoryB,
      repositoryB,
      second.transientStore,
      statusLeaseCoordinator: coordinator,
    );
    await tester.pumpWidget(
      hermesRichApp(
        first,
        first.repository,
        first.repository,
        chatScope: ownerA,
      ),
    );
    await tester.pumpAndSettle();
    first.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.textContaining('Hermes is working…'), findsOneWidget);

    final container = await _container(tester);
    second.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.typing,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    container.updateOverrides(
      hermesRichOverrides(
        first,
        first.repository,
        first.repository,
        statusStore: second.transientStore,
        chatScope: ownerA,
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.textContaining('Hermes is working…'), findsOneWidget);
    expect(find.textContaining('Hermes is typing…'), findsNothing);

    container.updateOverrides(
      hermesRichOverrides(
        first,
        repositoryB,
        repositoryB,
        statusStore: second.transientStore,
        chatScope: ownerB,
      ),
    );
    await pumpHermesFrames(tester);
    expect(repositoryB.bindingReleases, hasLength(1));
    expect(find.textContaining('Hermes is working…'), findsNothing);
    repositoryB.bindingReleases.single.complete();
    await pumpHermesFrames(tester);
    expect(find.textContaining('Hermes is typing…'), findsOneWidget);

    final routeStatuses = <HermesTransientStatus?>[];
    final otherStatuses = <HermesTransientStatus?>[];
    final routeSubscription = second.transientStore
        .watch(gatewayId: 'rich-gateway', channelId: 'rich-channel')
        .listen(routeStatuses.add);
    final otherSubscription = second.transientStore
        .watch(gatewayId: 'rich-gateway', channelId: 'other-channel')
        .listen(otherStatuses.add);
    addTearDown(routeSubscription.cancel);
    addTearDown(otherSubscription.cancel);
    final expiry = DateTime.now().add(const Duration(minutes: 1));
    second.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: expiry,
      ),
    );
    second.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'other-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: expiry,
      ),
    );
    await pumpHermesFrames(tester);
    await disposeHermesScreen(tester);

    expect(routeStatuses.last, isNull);
    expect(otherStatuses.last, isNotNull);
    second.transientStore.accept(
      const HermesTransientStatusClear(
        gatewayId: 'rich-gateway',
        channelId: 'other-channel',
      ),
    );
  });

  testWidgets('repository-first stale binding cannot clear current B status', (
    tester,
  ) async {
    final first = await HermesRichTestFixture.create();
    final second = await HermesRichTestFixture.create();
    final repositoryB = ControlledHermesRepository(
      second.repository,
      holdBindings: true,
    );
    addTearDown(repositoryB.dispose);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await tester.pumpWidget(
      hermesRichApp(first, first.repository, first.repository),
    );
    await tester.pumpAndSettle();
    first.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.textContaining('Hermes is working…'), findsOneWidget);

    final container = await _container(tester);
    container.updateOverrides(
      hermesRichOverrides(
        first,
        repositoryB,
        repositoryB,
        statusStore: first.transientStore,
      ),
    );
    await pumpHermesFrames(tester);
    expect(repositoryB.bindingReleases, hasLength(1));
    expect(find.textContaining('Hermes is working…'), findsNothing);

    container.updateOverrides(
      hermesRichOverrides(
        first,
        repositoryB,
        repositoryB,
        statusStore: second.transientStore,
      ),
    );
    await pumpHermesFrames(tester);
    expect(repositoryB.bindingReleases, hasLength(2));
    second.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.typing,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    repositoryB.bindingReleases.last.complete();
    await pumpHermesFrames(tester);
    expect(find.textContaining('Hermes is typing…'), findsOneWidget);

    repositoryB.bindingReleases.first.complete();
    await pumpHermesFrames(tester);
    expect(find.textContaining('Hermes is typing…'), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  testWidgets('fast repository binding waits for the coherent owner boundary', (
    tester,
  ) async {
    final first = await HermesRichTestFixture.create();
    final second = await HermesRichTestFixture.create();
    final repositoryB = ControlledHermesRepository(second.repository);
    addTearDown(repositoryB.dispose);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    final coordinator = HermesTransientStatusLeaseCoordinator();
    final ownerA = hermesChatScope(
      first.repository,
      first.repository,
      first.transientStore,
      statusLeaseCoordinator: coordinator,
    );
    final ownerB = hermesChatScope(
      repositoryB,
      repositoryB,
      second.transientStore,
      statusLeaseCoordinator: coordinator,
    );
    await tester.pumpWidget(
      hermesRichApp(
        first,
        first.repository,
        first.repository,
        chatScope: ownerA,
      ),
    );
    await tester.pumpAndSettle();
    first.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    second.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.typing,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.textContaining('Hermes is working…'), findsOneWidget);

    final container = await _container(tester);
    container.updateOverrides(
      hermesRichOverrides(
        first,
        repositoryB,
        repositoryB,
        statusStore: first.transientStore,
        chatScope: ownerA,
      ),
    );
    await pumpHermesFrames(tester);

    expect(find.textContaining('Hermes is working…'), findsOneWidget);
    expect(find.textContaining('Hermes is typing…'), findsNothing);

    container.updateOverrides(
      hermesRichOverrides(
        first,
        repositoryB,
        repositoryB,
        statusStore: second.transientStore,
        chatScope: ownerB,
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.textContaining('Hermes is working…'), findsNothing);
    expect(find.textContaining('Hermes is typing…'), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  testWidgets('pending binding clears its exact route channel after exit', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(
      fixture.repository,
      holdBindings: true,
    );
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    final routeStatuses = <HermesTransientStatus?>[];
    final otherStatuses = <HermesTransientStatus?>[];
    final routeSubscription = fixture.transientStore
        .watch(gatewayId: 'rich-gateway', channelId: 'rich-channel')
        .listen(routeStatuses.add);
    final otherSubscription = fixture.transientStore
        .watch(gatewayId: 'rich-gateway', channelId: 'other-channel')
        .listen(otherStatuses.add);
    addTearDown(routeSubscription.cancel);
    addTearDown(otherSubscription.cancel);
    final expiry = DateTime.now().add(const Duration(minutes: 1));
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: expiry,
      ),
    );
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'other-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: expiry,
      ),
    );
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await pumpHermesFrames(tester);
    expect(repository.bindingReleases, hasLength(1));

    await disposeHermesScreen(tester);
    repository.bindingReleases.single.complete();
    await pumpHermesFrames(tester);

    expect(routeStatuses.last, isNull);
    expect(otherStatuses.last, isNotNull);
    fixture.transientStore.accept(
      const HermesTransientStatusClear(
        gatewayId: 'rich-gateway',
        channelId: 'other-channel',
      ),
    );
  });

  testWidgets('late old binding cannot clear a reopened successor route', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(
      fixture.repository,
      holdBindings: true,
    );
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    final showOld = ValueNotifier<bool>(true);
    final showNew = ValueNotifier<bool>(false);
    addTearDown(showOld.dispose);
    addTearDown(showNew.dispose);
    final observed = <HermesTransientStatus?>[];
    final subscription = fixture.transientStore
        .watch(gatewayId: 'rich-gateway', channelId: 'rich-channel')
        .listen(observed.add);
    addTearDown(subscription.cancel);

    Widget routes() => ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[showOld, showNew]),
      builder: (context, _) => Stack(
        children: <Widget>[
          if (showOld.value)
            ChatScreen(
              key: const ValueKey('old-hermes-route'),
              conversationId: fixture.conversation.id,
            ),
          if (showNew.value)
            ChatScreen(
              key: const ValueKey('new-hermes-route'),
              conversationId: fixture.conversation.id,
            ),
        ],
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: hermesRichOverrides(fixture, repository, repository),
        child: routes(),
      ),
    );
    await pumpHermesFrames(tester);
    expect(repository.bindingReleases, hasLength(1));
    showNew.value = true;
    await pumpHermesFrames(tester);
    expect(repository.bindingReleases, hasLength(2));
    repository.bindingReleases.last.complete();
    await pumpHermesFrames(tester);
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.typing,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await pumpHermesFrames(tester);
    expect(observed.last, isNotNull);

    showOld.value = false;
    await pumpHermesFrames(tester);
    repository.bindingReleases.first.complete();
    await pumpHermesFrames(tester);

    expect(observed.last, isNotNull);
    expect(find.textContaining('Hermes is typing…'), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  testWidgets('OpenClaw header Stop stays available after the working hint', (
    tester,
  ) async {
    final messenger = _HeldInteractiveMessenger();
    final fixture = await _openChatForHeaderStop(
      tester,
      messenger,
      profile: _openClaw,
    );
    _showWorkingHint(fixture, const Duration(seconds: 6));
    await pumpHermesFrames(tester);
    expect(_noticeStop, findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(_noticeStop, findsNothing);

    await _openHeaderMenu(tester);
    final stop = find.text('Stop');
    expect(stop, findsOneWidget);
    expect(
      tester.getTopLeft(stop).dy,
      lessThan(tester.getTopLeft(find.text('Rename')).dy),
    );
    expect(tester.getSemantics(stop).label, 'Stop');
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(messenger.stopCalls, 1);

    await _openHeaderMenu(tester);
    expect(stop, findsOneWidget);
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(stop, findsNothing);
    expect(messenger.stopCalls, 1);

    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: 'stop-action',
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.text('Stop requested.'), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  testWidgets('OpenClaw header Stop recovers after an address read times out', (
    tester,
  ) async {
    final messenger = _HeldInteractiveMessenger();
    final firstRead = Completer<void>();
    final repository = _RecoveringAddressRepository()..firstRead = firstRead;
    final fixture = await _openChatForHeaderStop(
      tester,
      messenger,
      profile: _openClaw,
      addressRepository: repository,
    );
    final container = await _container(tester);
    final address = hermesNativeConversationAddressProvider(
      fixture.conversation.id,
    );
    expect(container.read(address).isLoading, isTrue);
    await tester.pump(InteractionBudgets.storage);
    expect(container.read(address).asData?.value, isNull);
    expect(container.read(address).isLoading, isFalse);
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=performance.bounded_operation.timed_out'),
          contains('boundedEvent=ui_guarded_action_failed'),
        ),
      ),
    );

    repository.resolved = true;
    firstRead.complete();
    await _openHeaderMenu(tester);
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();

    expect(
      (
        messenger.stopCalls,
        find.textContaining('could not complete this action').evaluate().length,
      ),
      (1, 0),
    );
    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: 'recovered-stop',
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.text('Stop requested.'), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  testWidgets('OpenClaw header Stop reports an unresolved address', (
    tester,
  ) async {
    final messenger = _HeldInteractiveMessenger();
    final repository = _RecoveringAddressRepository();
    await _openChatForHeaderStop(
      tester,
      messenger,
      profile: _openClaw,
      addressRepository: repository,
    );
    await _openHeaderMenu(tester);
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();

    expect(messenger.stopCalls, 0);
    expect(repository.reads, 2);
    expect(
      find.textContaining('could not complete this action'),
      findsOneWidget,
    );
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=ui.guarded_action.failed'),
          contains('operation=agent_native_control'),
          contains('reason=unavailable'),
          contains('errorCode=agent_selection_unavailable'),
        ),
      ),
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('OpenClaw header Stop correlates a fresh address timeout', (
    tester,
  ) async {
    final messenger = _HeldInteractiveMessenger();
    final freshRead = Completer<void>();
    final repository = _RecoveringAddressRepository()..freshRead = freshRead;
    await _openChatForHeaderStop(
      tester,
      messenger,
      profile: _openClaw,
      addressRepository: repository,
    );
    expect(repository.reads, 1);
    await _tapHeaderStop(tester);
    expect(repository.reads, 2);
    expect(find.textContaining('could not complete this action'), findsNothing);

    await tester.pump(InteractionBudgets.storage);
    await pumpHermesFrames(tester);
    expect(messenger.stopCalls, 0);
    expect(
      find.textContaining('could not complete this action'),
      findsOneWidget,
    );

    final start = errorLogs.singleWhere(
      (line) =>
          line.contains('event=ui.hermes_chat_action.started') &&
          line.contains('operation=native_stop_address_refresh'),
    );
    final operationId = RegExp(
      r'\boperationId=(\d+)\b',
    ).firstMatch(start)!.group(1)!;
    final correlation = matches(RegExp('\\boperationId=$operationId\\b'));
    expect(
      errorLogs,
      containsAllInOrder([
        start,
        allOf(
          contains('event=performance.bounded_operation.timed_out'),
          contains('operation=native_stop_address_refresh'),
          contains('errorCode=operation_timed_out'),
          contains('elapsedMs='),
          correlation,
        ),
        allOf(
          contains('event=ui.guarded_action.failed'),
          contains('reason=unavailable'),
          correlation,
        ),
      ]),
    );

    repository.resolved = true;
    freshRead.complete();
    await pumpHermesFrames(tester);
    expect(messenger.stopCalls, 0);
    await disposeHermesScreen(tester);
  });

  testWidgets('OpenClaw header refuses a second pending address read', (
    tester,
  ) async {
    final messenger = _HeldInteractiveMessenger();
    final readA = Completer<void>();
    final readB = Completer<void>();
    final repository = _RecoveringAddressRepository()..freshRead = readA;
    final fixture = await _openChatForHeaderStop(
      tester,
      messenger,
      profile: _openClaw,
      addressRepository: repository,
    );
    _showWorkingHint(fixture, const Duration(minutes: 1));
    await pumpHermesFrames(tester);

    await tester.tap(_noticeStop);
    await tester.pump();
    expect(messenger.stopCalls, 1);
    await _tapHeaderStop(tester);
    expect(repository.reads, 2);
    const refresh = 'operation=native_stop_address_refresh';
    const started = 'event=ui.hermes_chat_action.started';
    final startA = errorLogs.singleWhere(
      (line) => line.contains(started) && line.contains(refresh),
    );
    final idA = RegExp(r'\boperationId=(\d+)\b').firstMatch(startA)!.group(1)!;
    final correlationA = matches(RegExp('\\boperationId=$idA\\b'));

    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.unknown,
        clientActionId: 'original-stop',
      ),
    );
    await pumpHermesFrames(tester);
    expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);
    messenger.stop = Completer<HermesLiveStopResult>();

    repository.freshRead = readB;
    await _tapHeaderStop(tester);
    repository.resolved = true;
    // Only the competing refresh, if admitted, stays held. The controller's
    // later ownership recheck can read the address immediately.
    repository.freshRead = null;
    readA.complete();
    await pumpHermesFrames(tester);
    final headerResult = find
        .text('Not confirmed. Check this chat before trying again.')
        .evaluate()
        .length;
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=ui.hermes_chat_action.ok'),
          contains(refresh),
          correlationA,
        ),
      ),
    );
    await tester.pump(InteractionBudgets.storage);
    await pumpHermesFrames(tester);
    expect(
      errorLogs,
      isNot(contains(allOf(contains('reason=unavailable'), correlationA))),
    );
    expect(find.textContaining('could not complete this action'), findsNothing);
    expect(
      errorLogs.where(
        (line) => line.contains(started) && line.contains(refresh),
      ),
      [startA],
    );
    expect(repository.reads, 3);
    expect(headerResult, 1);
    expect(messenger.stopCalls, 1);

    // The next admitted header tap starts a fresh request after R1.
    await _tapHeaderStop(tester);
    expect(messenger.stopCalls, 2);
    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: 'retry-stop',
      ),
    );
    readB.complete();
    await pumpHermesFrames(tester);
    await disposeHermesScreen(tester);
  });

  testWidgets(
    'OpenClaw header refuses a second address read across interactive-route replacement',
    (tester) async {
      final messengerA = _HeldInteractiveMessenger();
      final messengerB = _HeldInteractiveMessenger();
      final readA = Completer<void>();
      final readB = Completer<void>();
      final repository = _RecoveringAddressRepository()..freshRead = readA;
      late ValueChanged<HermesInteractiveMessenger> replaceInteractive;
      await _openChatForHeaderStop(
        tester,
        messengerA,
        profile: _openClaw,
        addressRepository: repository,
        bindReplacement: (replace) => replaceInteractive = replace,
      );
      final header = find.byType(HermesChatHeader);
      final stopA = tester.widget<HermesChatHeader>(header).onStop;
      expect(stopA, isNotNull);
      expect(repository.reads, 1);
      await _tapHeaderStop(tester);
      expect(repository.reads, 2);
      const refresh = 'operation=native_stop_address_refresh';
      final starts = errorLogs.where(
        (line) =>
            line.contains('event=ui.hermes_chat_action.started') &&
            line.contains(refresh),
      );
      final startA = starts.single;
      final idA = RegExp(
        r'\boperationId=(\d+)\b',
      ).firstMatch(startA)!.group(1)!;
      final correlationA = matches(RegExp('\\boperationId=$idA\\b'));
      void expectNoFeedback() {
        expect(errorLogs, isNot(contains(contains('reason=unavailable'))));
        expect(
          find.textContaining('could not complete this action'),
          findsNothing,
        );
        expect(find.text('Stop requested.'), findsNothing);
        expect(
          find.text('Not confirmed. Check this chat before trying again.'),
          findsNothing,
        );
      }

      replaceInteractive(messengerB);
      await pumpHermesFrames(tester);
      final stopB = tester.widget<HermesChatHeader>(header).onStop;
      expect(stopB, isNotNull);
      expect(stopB, isNot(same(stopA)));
      repository.freshRead = readB;
      await _tapHeaderStop(tester);
      expect(repository.reads, 2, reason: 'The rebound header must refuse B');
      expect(starts, [startA]);
      expect(messengerA.stopCalls, 0);
      expect(messengerB.stopCalls, 0);
      expectNoFeedback();

      repository
        ..resolved = true
        ..freshRead = null;
      readA.complete();
      await pumpHermesFrames(tester);
      expect(
        errorLogs.where(
          (line) =>
              line.contains('event=ui.hermes_chat_action.ok') &&
              line.contains(refresh),
        ),
        [correlationA],
      );
      expect(messengerA.stopCalls, 0);
      expect(messengerB.stopCalls, 0);
      expectNoFeedback();

      await _tapHeaderStop(tester);
      expect(readB.isCompleted, isFalse);
      expect(messengerA.stopCalls, 0);
      expect(messengerB.stopCalls, 1);
      messengerB.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'rebound-stop',
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.text('Stop requested.'), findsOneWidget);
      readB.complete();
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw header fences an invalidated partition during address read',
    (tester) async {
      final messenger = _HeldInteractiveMessenger();
      final pendingRead = Completer<void>();
      final repository = _RecoveringAddressRepository()
        ..freshRead = pendingRead;
      final replacementRepository = FakeConversations();
      final fixture = await _openChatForHeaderStop(
        tester,
        messenger,
        profile: _openClaw,
        addressRepository: repository,
        replacementAddressRepository: replacementRepository,
      );
      replacementRepository.route = repository.route;
      final container = await _container(tester);
      final address = hermesNativeConversationAddressProvider(
        fixture.conversation.id,
      );
      await _tapHeaderStop(tester);
      expect(repository.reads, 2);
      expect(container.read(address).isLoading, isTrue);
      expect(messenger.stopCalls, 0);

      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await pumpHermesFrames(tester);
      expect(
        container.read(hermesNativeControlsRepositoryProvider),
        same(replacementRepository),
      );
      expect(
        container.read(address).asData?.value,
        replacementRepository.route,
      );

      repository.resolved = true;
      pendingRead.complete();
      await pumpHermesFrames(tester);
      expect(messenger.stopCalls, 0);
      expect(
        find.textContaining('could not complete this action'),
        findsNothing,
      );
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw header releases its address reservation at the original deadline during partition reload',
    (tester) async {
      final messenger = _HeldInteractiveMessenger();
      final readA = Completer<void>();
      final replacementEvaluation = Completer<void>();
      final readB = Completer<void>();
      final repository = _RecoveringAddressRepository()..freshRead = readA;
      final replacement = _RecoveringAddressRepository()
        ..firstRead = replacementEvaluation
        ..freshRead = readB;
      final fixture = await _openChatForHeaderStop(
        tester,
        messenger,
        profile: _openClaw,
        addressRepository: repository,
        replacementAddressRepository: replacement,
      );
      replacement.route = repository.route;
      final container = await _container(tester);
      final access = container.read(localDataPartitionAccessProvider.notifier);
      final address = hermesNativeConversationAddressProvider(
        fixture.conversation.id,
      );
      expect(repository.reads, 1);
      expect(container.read(address).asData?.value, isNull);
      await _tapHeaderStop(tester);
      expect(repository.reads, 2);
      final startA = _headerAddressStarts(errorLogs).single;
      final correlationA = _headerAddressCorrelation(startA);

      // The tap helper has already advanced 300 ms since selection.
      await tester.pump(const Duration(seconds: 5));
      access.setAccess(LocalDataPartitionAccess.switching);
      await pumpHermesFrames(tester);
      expect(
        container.read(hermesNativeControlsRepositoryProvider),
        same(replacement),
      );
      expect(replacement.reads, 1);
      expect(container.read(address).isLoading, isTrue);
      expect(
        errorLogs,
        isNot(contains(contains('errorCode=operation_timed_out'))),
      );
      await tester.pump(const Duration(milliseconds: 700));
      await pumpHermesFrames(tester);

      expect(
        errorLogs.where(
          (line) =>
              line.contains('event=performance.bounded_operation.timed_out') &&
              line.contains('operation=native_stop_address_refresh'),
        ),
        [
          allOf(
            correlationA,
            contains('errorCode=operation_timed_out'),
            contains('elapsedMs='),
          ),
        ],
      );
      expect(
        errorLogs,
        isNot(contains(allOf(contains('reason=unavailable'), correlationA))),
      );
      expect(messenger.stopCalls, 0);
      expect(container.read(address).isLoading, isTrue);
      _expectNoHeaderStopFeedback();

      await _tapHeaderStop(tester);
      expect(
        replacement.reads,
        2,
        reason: 'B must start at the original deadline',
      );
      expect(_headerAddressStarts(errorLogs), [startA, isNot(correlationA)]);
      final correlationB = _headerAddressCorrelation(
        _headerAddressStarts(errorLogs).last,
      );
      expect(replacementEvaluation.isCompleted, isFalse);
      expect(messenger.stopCalls, 0);

      repository
        ..resolved = true
        ..freshRead = null;
      replacement.resolved = true;
      access.setAccess(LocalDataPartitionAccess.ready);
      await pumpHermesFrames(tester);
      expect(
        container.read(hermesNativeControlsRepositoryProvider),
        same(repository),
      );
      readA.complete();
      await pumpHermesFrames(tester);
      replacementEvaluation.complete();
      await pumpHermesFrames(tester);
      readB.complete();
      await pumpHermesFrames(tester);
      expect(messenger.stopCalls, 0);
      expect(
        errorLogs,
        isNot(
          contains(
            allOf(
              contains('reason=unavailable'),
              anyOf(correlationA, correlationB),
            ),
          ),
        ),
      );
      _expectNoHeaderStopFeedback();
      await disposeHermesScreen(tester);
    },
  );

  for (final (error, code) in [
    (StateError('synthetic address read failure'), 'operation_invalid_state'),
    (Exception('synthetic address read failure'), 'bounded_operation_failed'),
  ]) {
    testWidgets('OpenClaw header correlates a thrown address read ($code)', (
      tester,
    ) async {
      final messenger = _HeldInteractiveMessenger();
      final read = Completer<void>();
      final repository = _RecoveringAddressRepository()..freshRead = read;
      await _openChatForHeaderStop(
        tester,
        messenger,
        profile: _openClaw,
        addressRepository: repository,
      );
      await _tapHeaderStop(tester);
      expect(repository.reads, 2);
      final start = _headerAddressStarts(errorLogs).single;
      final correlation = _headerAddressCorrelation(start);
      read.completeError(error);
      await pumpHermesFrames(tester);

      final correlated = errorLogs.where(
        (line) => correlation.matches(line, {}),
      );
      expect(correlated, [
        start,
        allOf(
          contains('event=ui.guarded_action.failed'),
          contains('operation=native_stop_address_refresh'),
          contains('errorCode=$code'),
          contains('elapsedMs='),
        ),
        allOf(
          contains('event=ui.guarded_action.failed'),
          contains('reason=unavailable'),
          contains('errorCode=agent_selection_unavailable'),
        ),
      ]);
      expect(messenger.stopCalls, 0);
      expect(
        find.textContaining('could not complete this action'),
        findsOneWidget,
      );
      await disposeHermesScreen(tester);
    });
  }

  testWidgets('OpenClaw notice retries a settled Stop during header refresh', (
    tester,
  ) async {
    final messenger = _HeldInteractiveMessenger();
    final freshRead = Completer<void>();
    final repository = _RecoveringAddressRepository()..freshRead = freshRead;
    final fixture = await _openChatForHeaderStop(
      tester,
      messenger,
      profile: _openClaw,
      addressRepository: repository,
    );
    _showWorkingHint(fixture, const Duration(minutes: 1));
    await pumpHermesFrames(tester);

    await tester.tap(_noticeStop);
    await tester.pump();
    expect(messenger.stopCalls, 1);
    await _tapHeaderStop(tester);
    expect(repository.reads, 2);
    expect(messenger.stopCalls, 1);

    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.unknown,
        clientActionId: 'original-stop',
      ),
    );
    await pumpHermesFrames(tester);
    expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);

    messenger.stop = Completer<HermesLiveStopResult>();
    await tester.tap(_noticeStop);
    await tester.pump();
    expect(messenger.stopCalls, 2);

    repository.resolved = true;
    freshRead.complete();
    await pumpHermesFrames(tester);
    expect(messenger.stopCalls, 2);
    expect(
      find.text('Not confirmed. Check this chat before trying again.'),
      findsOneWidget,
    );
    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: 'retry-stop',
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.textContaining('Stop requested.'), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  for (final noticeFirst in [true, false]) {
    final firstSurface = noticeFirst ? 'notice' : 'header';
    testWidgets('OpenClaw Stop shares the in-flight $firstSurface request', (
      tester,
    ) async {
      final messenger = _HeldInteractiveMessenger();
      final fixture = await _openChatForHeaderStop(
        tester,
        messenger,
        profile: _openClaw,
      );
      _showWorkingHint(fixture, const Duration(minutes: 1));
      await pumpHermesFrames(tester);

      if (noticeFirst) {
        await tester.tap(_noticeStop);
        await tester.pump();
        expect(messenger.stopCalls, 1);
        await _tapHeaderStop(tester);
      } else {
        await _tapHeaderStop(tester);
        expect(messenger.stopCalls, 1);
        await tester.tap(_noticeStop);
        await tester.pump();
      }
      expect(messenger.stopCalls, 1);

      messenger.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'stop-action',
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.text('Stop requested.'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hermes-transient-status')),
          matching: find.textContaining('Stop requested.'),
        ),
        findsOneWidget,
      );
      await disposeHermesScreen(tester);
    });
  }

  testWidgets(
    'OpenClaw notice shares a pending header Stop after encrypted routing becomes ready',
    (tester) async {
      final legacy = _HeldInteractiveMessenger();
      final encrypted = _HeldInteractiveMessenger();
      const requested = HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: 'shared-stop',
      );
      addTearDown(() {
        if (!legacy.stop.isCompleted) legacy.stop.complete(requested);
        if (!encrypted.stop.isCompleted) encrypted.stop.complete(requested);
      });
      late ValueChanged<HermesInteractiveMessenger> replaceInteractive;
      final fixture = await _openChatForHeaderStop(
        tester,
        legacy,
        profile: _openClaw,
        bindReplacement: (replace) => replaceInteractive = replace,
      );
      replaceInteractive(
        HermesTransportInteractions(
          null,
          legacy,
          fixture.repository,
          fixture.repository,
          const {'encrypted-gateway'},
        ),
      );
      await pumpHermesFrames(tester);
      _showWorkingHint(fixture, const Duration(minutes: 1));
      await pumpHermesFrames(tester);

      final header = find.byType(HermesChatHeader);
      final headerElement = tester.element(header);
      final stopA = tester.widget<HermesChatHeader>(header).onStop;
      expect(stopA, isNotNull);
      await _tapHeaderStop(tester);
      await pumpHermesFrames(tester);
      expect(legacy.stopCalls, 1);
      expect(legacy.stop.isCompleted, isFalse);
      expect(encrypted.stopCalls, 0);
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);

      replaceInteractive(
        HermesTransportInteractions(
          encrypted,
          legacy,
          fixture.repository,
          fixture.repository,
          const {'encrypted-gateway'},
        ),
      );
      await pumpHermesFrames(tester);
      expect(tester.element(header), same(headerElement));
      final stopB = tester.widget<HermesChatHeader>(header).onStop;
      expect(stopB, isNotNull);
      expect(stopB, isNot(same(stopA)));
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(legacy.stop.isCompleted, isFalse);
      expect(legacy.stopCalls, 1);
      expect(encrypted.stopCalls, 0);

      legacy.stop.complete(requested);
      await pumpHermesFrames(tester);
      const feedback = 'Stop requested.';
      expect(find.text(feedback), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hermes-transient-status')),
          matching: find.textContaining(feedback),
        ),
        findsOneWidget,
      );
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);
      legacy.stop = Completer<HermesLiveStopResult>();
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(legacy.stopCalls, 2);
      expect(encrypted.stopCalls, 0);

      legacy.stop.complete(requested);
      await pumpHermesFrames(tester);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw notice dispatches to a different messenger while header Stop is pending',
    (tester) async {
      final routed = await _openChatForRoutedStop(tester);
      await _tapHeaderStop(tester);
      expect(routed.legacy.stopCalls, 1);
      expect(routed.legacy.stop.isCompleted, isFalse);
      expect(routed.encrypted.stopCalls, 0);

      routed.makeEncryptedReady(pinConversation: true);
      await pumpHermesFrames(tester);
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 1);
      expect(routed.encrypted.stopCalls, 1);
      expect(routed.legacy.stop.isCompleted, isFalse);

      routed.encrypted.stop.complete(_routedStopRequested);
      await pumpHermesFrames(tester);
      expect(find.textContaining('Stop requested.'), findsOneWidget);
      routed.legacy.stop.complete(_routedStopRequested);
      await pumpHermesFrames(tester);
      expect(find.textContaining('Stop requested.'), findsOneWidget);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw header shares a pending notice Stop after encrypted routing becomes ready',
    (tester) async {
      final routed = await _openChatForRoutedStop(tester);
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 1);
      expect(routed.legacy.stop.isCompleted, isFalse);

      routed.makeEncryptedReady();
      await pumpHermesFrames(tester);
      await _tapHeaderStop(tester);
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 1);
      expect(routed.encrypted.stopCalls, 0);
      expect(routed.legacy.stop.isCompleted, isFalse);

      routed.legacy.stop.complete(_routedStopRequested);
      await pumpHermesFrames(tester);
      expect(find.text('Stop requested.'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hermes-transient-status')),
          matching: find.textContaining('Stop requested.'),
        ),
        findsNothing,
      );
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw shared Stop failure is reported once and releases the notice',
    (tester) async {
      final routed = await _openChatForRoutedStop(tester);
      await _tapHeaderStop(tester);
      expect(routed.legacy.stopCalls, 1);
      routed.makeEncryptedReady();
      await pumpHermesFrames(tester);
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 1);
      expect(routed.encrypted.stopCalls, 0);
      expect(routed.legacy.stop.isCompleted, isFalse);

      const detail = 'private-leaf-failure-sentinel';
      routed.legacy.stop.completeError(StateError(detail));
      await pumpHermesFrames(tester);
      final failures = errorLogs.where(
        (line) =>
            line.contains('event=ui.guarded_action.failed') &&
            line.contains('operation=agent_native_control'),
      );
      expect(failures, [
        allOf(
          contains('errorCode=agent_selection_unavailable'),
          contains('errorRuntimeType=StateError'),
        ),
      ]);
      expect(errorLogs, isNot(contains(contains(detail))));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hermes-transient-status')),
          matching: find.textContaining('Stop request not confirmed.'),
        ),
        findsOneWidget,
      );
      _expectNoHeaderStopFeedback();

      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);
      routed.legacy.stop = Completer<HermesLiveStopResult>();
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 2);
      routed.legacy.stop.complete(_routedStopRequested);
      await pumpHermesFrames(tester);
      expect(find.textContaining('Stop requested.'), findsOneWidget);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw rebound notice releases at the stalled Stop flight deadline',
    (tester) async {
      final routed = await _openChatForRoutedStop(tester);
      final preparation = routed.legacy.stop;
      await _tapHeaderStop(tester);
      expect(routed.legacy.stopCalls, 1);
      routed.makeEncryptedReady();
      await pumpHermesFrames(tester);
      final joinDelay = InteractionBudgets.network ~/ 2;
      await tester.pump(joinDelay);
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);

      const lastSecond = Duration(seconds: 1);
      await tester.pump(InteractionBudgets.network - joinDelay - lastSecond);
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNull);
      expect(routed.legacy.stopCalls, 1);
      await tester.pump(lastSecond);
      await pumpHermesFrames(tester);
      expect(
        find.textContaining('Stop request not confirmed.'),
        findsOneWidget,
      );
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);
      expect(preparation.isCompleted, isFalse);
      expect(routed.legacy.stopCalls, 1);
      expect(
        errorLogs.where(
          (line) =>
              line.contains('event=ui.guarded_action.failed') &&
              line.contains('operation=agent_native_control') &&
              line.contains('errorCode=operation_timed_out'),
        ),
        hasLength(1),
      );
      preparation.complete(_routedStopRequested);
      await pumpHermesFrames(tester);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw notice Stop releases when its binding read outlives the storage budget',
    (tester) async {
      final routed = await _openChatForRoutedStop(tester, holdBindings: true);
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      final read = routed.bindings.bindingReleases.single;

      const lastSecond = Duration(seconds: 1);
      await tester.pump(InteractionBudgets.storage - lastSecond);
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNull);
      await tester.pump(lastSecond);
      await pumpHermesFrames(tester);
      expect(
        errorLogs.where(
          (line) =>
              line.contains('event=ui.guarded_action.failed') &&
              line.contains('operation=agent_native_control'),
        ),
        [
          allOf(
            contains('phase=binding_read'),
            contains('errorCode=operation_timed_out'),
            contains('errorRuntimeType=TimeoutException'),
          ),
        ],
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hermes-transient-status')),
          matching: find.textContaining('This request is no longer available.'),
        ),
        findsOneWidget,
      );
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);

      read.complete();
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 0);
      expect(routed.encrypted.stopCalls, 0);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw notice Stop logs a vanished binding with its reason and stack',
    (tester) async {
      final routed = await _openChatForRoutedStop(tester, holdBindings: true);
      final tapped = tester.binding.clock.now();
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      final held = tester.binding.clock.now().difference(tapped);
      // An invented frame; the formatter keeps a VM frame line verbatim.
      const frame =
          '#0      inventedStopBindingVanish '
          '(package:unboundchat/features/hermes/invented_stop_fixture.dart:41:7)';
      routed.bindings.bindingReleases.single.completeError(
        const HermesMessengerException(HermesMessengerFailure.channelNotFound),
        StackTrace.fromString('$frame\n'),
      );
      await pumpHermesFrames(tester);

      expect(
        errorLogs.where(
          (line) =>
              line.contains('event=ui.guarded_action.failed') &&
              line.contains('operation=agent_native_control'),
        ),
        [
          allOf(
            contains('phase=binding_read'),
            contains('errorCode=agent_selection_unavailable'),
            contains('errorRuntimeType=ApplicationError'),
            contains('reason=channel_not_found'),
            matches(RegExp(r'\boperationId=\d+\b')),
            matches(RegExp('\\bdurationMs=${held.inMilliseconds}\\b')),
            contains('\n  Stack: $frame'),
          ),
        ],
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hermes-transient-status')),
          matching: find.textContaining('This request is no longer available.'),
        ),
        findsOneWidget,
      );
      expect(tester.widget<TextButton>(_noticeStop).onPressed, isNotNull);
      expect(routed.legacy.stopCalls, 0);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw Stop deadline and its late leaf failure share one operation id',
    (tester) async {
      final routed = await _openChatForRoutedStop(tester);
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 1);
      await tester.pump(InteractionBudgets.network);
      await pumpHermesFrames(tester);
      routed.legacy.stop.completeError(StateError('late leaf failure'));
      await pumpHermesFrames(tester);

      // A later request after the first settled has its own identity.
      routed.legacy.stop = Completer<HermesLiveStopResult>();
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 2);
      routed.legacy.stop.completeError(StateError('second leaf failure'));
      await pumpHermesFrames(tester);

      final failures = errorLogs
          .where(
            (line) =>
                line.contains('event=ui.guarded_action.failed') &&
                line.contains('operation=agent_native_control'),
          )
          .toList();
      expect(failures, [
        allOf(
          contains('phase=flight_deadline'),
          contains('errorCode=operation_timed_out'),
        ),
        allOf(contains('phase=leaf'), contains('errorRuntimeType=StateError')),
        allOf(contains('phase=leaf'), contains('errorRuntimeType=StateError')),
      ]);
      final operationIds = [
        for (final line in failures)
          RegExp(r'\boperationId=(\d+)\b').firstMatch(line)?.group(1),
      ];
      expect(operationIds.first, isNotNull);
      expect(operationIds[1], operationIds.first);
      expect(operationIds.last, allOf(isNotNull, isNot(operationIds.first)));
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'OpenClaw post-deadline tap starts a flight that survives late old settlement',
    (tester) async {
      final routed = await _openChatForRoutedStop(tester);
      final preparation = routed.legacy.stop;
      addTearDown(() {
        if (!preparation.isCompleted) {
          preparation.complete(_routedStopRequested);
        }
      });
      await _tapHeaderStop(tester);
      expect(routed.legacy.stopCalls, 1);
      routed.makeEncryptedReady();
      await pumpHermesFrames(tester);
      await tester.pump(InteractionBudgets.network);
      expect(routed.legacy.stopCalls, 1);

      routed.legacy.stop = Completer<HermesLiveStopResult>();
      await tester.tap(_noticeStop);
      await pumpHermesFrames(tester);
      expect(routed.legacy.stopCalls, 2);
      expect(routed.legacy.stop.isCompleted, isFalse);

      preparation.complete(_routedStopRequested);
      await pumpHermesFrames(tester);
      routed.makeEncryptedReady();
      await pumpHermesFrames(tester);
      await _tapHeaderStop(tester);
      expect(routed.legacy.stopCalls, 2);
      expect(routed.encrypted.stopCalls, 0);
      routed.legacy.stop.complete(_routedStopRequested);
      await pumpHermesFrames(tester);
      expect(find.text('Stop requested.'), findsOneWidget);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets('throwing Stop reporter releases every joined caller', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    final messenger = _HeldInteractiveMessenger();
    const identity = LocalDataIdentity.guest();
    final leafError = StateError('leaf failed');
    final reporterError = StateError('reporter failed');
    final reported = <Object>[];
    final uncaught = <Object>[];
    final results = <HermesLiveStopResult>[];
    final flights = HermesLiveStopFlights((error, _, _, _, _) {
      reported.add(error);
      throw reporterError;
    });
    HermesInteractiveMessengerRoute openRoute() =>
        HermesInteractiveMessengerActions(
          identity: identity,
          repository: fixture.repository,
          partition: LocalDataPartitionState.ready(identity),
          partitionAccess: LocalDataPartitionAccess.ready,
          messenger: messenger,
          ownsAuthority: () => true,
        ).openRoute(fixture.conversation.id, liveStopFlights: flights);

    runZonedGuarded(() {
      messenger.stop = Completer<HermesLiveStopResult>();
      unawaited(openRoute().requestLiveStop().then(results.add));
      unawaited(openRoute().requestLiveStop().then(results.add));
      messenger.stop.completeError(leafError);
    }, (error, _) => uncaught.add(error));
    await tester.pump();

    expect(messenger.stopCalls, 1);
    expect(reported, [leafError]);
    expect(uncaught, [reporterError]);
    expect(
      results,
      List.filled(
        2,
        isA<HermesLiveStopResult>()
            .having(
              (result) => result.state,
              'state',
              HermesLiveStopState.unknown,
            )
            .having(
              (result) => result.clientActionId,
              'clientActionId',
              isNull,
            ),
      ),
    );
  });

  testWidgets('Hermes header keeps its menu and working notice Stop', (
    tester,
  ) async {
    final messenger = _HeldInteractiveMessenger();
    final fixture = await _openChatForHeaderStop(
      tester,
      messenger,
      profile: AgentProfile.hermesDefaults,
    );
    await _openHeaderMenu(tester);
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Stop'), findsNothing);
    Navigator.of(tester.element(find.byType(ChatScreen))).pop();
    await tester.pumpAndSettle();

    _showWorkingHint(fixture, const Duration(seconds: 6));
    await pumpHermesFrames(tester);
    await tester.tap(_noticeStop);
    expect(messenger.stopCalls, 1);
    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: 'stop-action',
      ),
    );
    await pumpHermesFrames(tester);
    expect(find.textContaining('Stop requested.'), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  testWidgets('live Stop is single-flight, truthful, and preserves draft', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    final messenger = _HeldInteractiveMessenger();
    const identity = LocalDataIdentity.guest();
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: fixture.repository,
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: messenger,
      ownsAuthority: () => true,
    );
    final scope = hermesChatScope(
      fixture.repository,
      fixture.repository,
      fixture.transientStore,
      interactiveMessengerActions: actions,
    );
    await tester.pumpWidget(
      hermesRichApp(
        fixture,
        fixture.repository,
        fixture.repository,
        chatScope: scope,
      ),
    );
    await tester.pumpAndSettle();
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await pumpHermesFrames(tester);
    await tester.enterText(_field(), 'draft remains byte exact');

    final stop = find.byKey(const ValueKey('hermes-live-stop'));
    await tester.tap(stop);
    await tester.tap(stop);
    expect(messenger.stopCalls, 1);
    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.unknown,
        clientActionId: 'action',
      ),
    );
    await pumpHermesFrames(tester);

    expect(find.textContaining('Stop request not confirmed.'), findsOneWidget);
    expect(
      tester.widget<TextField>(_field()).controller!.text,
      'draft remains byte exact',
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('covered live Stop settles its original route without retrying', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    final messenger = _HeldInteractiveMessenger();
    const identity = LocalDataIdentity.guest();
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: fixture.repository,
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: messenger,
      ownsAuthority: () => true,
    );
    final scope = hermesChatScope(
      fixture.repository,
      fixture.repository,
      fixture.transientStore,
      interactiveMessengerActions: actions,
    );
    addTearDown(() => disposeHermesScreen(tester));
    await tester.pumpWidget(
      hermesRichApp(
        fixture,
        fixture.repository,
        fixture.repository,
        chatScope: scope,
      ),
    );
    await tester.pumpAndSettle();

    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await pumpHermesFrames(tester);

    await tester.tap(find.byKey(const ValueKey('hermes-live-stop')));
    expect(messenger.stopCalls, 1);
    final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('covering route')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    messenger.stop.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: 'covered-stop',
      ),
    );
    await tester.pump();
    expect(find.text('covering route'), findsOneWidget);
    expect(messenger.stopCalls, 1);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.textContaining('Stop requested.'), findsOneWidget);
    expect(
      tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed,
      isNotNull,
    );
    expect(messenger.stopCalls, 1);
    await disposeHermesScreen(tester);
  });

  testWidgets('retained Stop tap cannot cross clear and reactivation', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    final messenger = _HeldInteractiveMessenger();
    addTearDown(() {
      if (!messenger.stop.isCompleted) {
        messenger.stop.complete(
          const HermesLiveStopResult(
            state: HermesLiveStopState.unavailable,
            clientActionId: null,
          ),
        );
      }
    });
    const identity = LocalDataIdentity.guest();
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: fixture.repository,
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: messenger,
      ownsAuthority: () => true,
    );
    final scope = hermesChatScope(
      fixture.repository,
      fixture.repository,
      fixture.transientStore,
      interactiveMessengerActions: actions,
    );
    addTearDown(() => disposeHermesScreen(tester));
    await tester.pumpWidget(
      hermesRichApp(
        fixture,
        fixture.repository,
        fixture.repository,
        chatScope: scope,
      ),
    );
    await tester.pumpAndSettle();
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await pumpHermesFrames(tester);
    final retainedStop = tester
        .widget<ButtonStyleButton>(
          find.byKey(const ValueKey('hermes-live-stop')),
        )
        .onPressed!;

    fixture.transientStore.accept(
      const HermesTransientStatusClear(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
      ),
    );
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.typing,
        expiresAt: DateTime.now().add(const Duration(minutes: 2)),
      ),
    );
    await pumpHermesFrames(tester);
    retainedStop();
    await tester.pump();

    expect(messenger.stopCalls, 0);
    expect(
      tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed,
      isNotNull,
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('expired and heartbeat-replaced Stop evidence is inert', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    final messenger = _HeldInteractiveMessenger();
    addTearDown(() {
      if (!messenger.stop.isCompleted) {
        messenger.stop.complete(
          const HermesLiveStopResult(
            state: HermesLiveStopState.unavailable,
            clientActionId: null,
          ),
        );
      }
    });
    const identity = LocalDataIdentity.guest();
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: fixture.repository,
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: messenger,
      ownsAuthority: () => true,
    );
    final scope = hermesChatScope(
      fixture.repository,
      fixture.repository,
      fixture.transientStore,
      interactiveMessengerActions: actions,
    );
    addTearDown(() => disposeHermesScreen(tester));
    await tester.pumpWidget(
      hermesRichApp(
        fixture,
        fixture.repository,
        fixture.repository,
        chatScope: scope,
      ),
    );
    await tester.pumpAndSettle();
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(milliseconds: 100)),
      ),
    );
    await pumpHermesFrames(tester);
    final expiredStop = tester
        .widget<ButtonStyleButton>(
          find.byKey(const ValueKey('hermes-live-stop')),
        )
        .onPressed!;

    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 150)),
    );
    expiredStop();
    await tester.pump();
    expect(messenger.stopCalls, 0);

    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await pumpHermesFrames(tester);
    final replacedStop = tester
        .widget<ButtonStyleButton>(
          find.byKey(const ValueKey('hermes-live-stop')),
        )
        .onPressed!;
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 2)),
      ),
    );
    await pumpHermesFrames(tester);
    replacedStop();
    await tester.pump();

    expect(messenger.stopCalls, 0);
    await disposeHermesScreen(tester);
  });

  testWidgets(
    'pending Stop survives heartbeat and does not label successor status',
    (tester) async {
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      final messenger = _HeldInteractiveMessenger();
      const identity = LocalDataIdentity.guest();
      final actions = HermesInteractiveMessengerActions(
        identity: identity,
        repository: fixture.repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messenger,
        ownsAuthority: () => true,
      );
      final scope = hermesChatScope(
        fixture.repository,
        fixture.repository,
        fixture.transientStore,
        interactiveMessengerActions: actions,
      );
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(
          fixture,
          fixture.repository,
          fixture.repository,
          chatScope: scope,
        ),
      );
      await tester.pumpAndSettle();
      fixture.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.working,
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      await pumpHermesFrames(tester);
      await tester.tap(find.byKey(const ValueKey('hermes-live-stop')));
      await tester.pump();
      expect(messenger.stopCalls, 1);

      fixture.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.typing,
          expiresAt: DateTime.now().add(const Duration(minutes: 2)),
        ),
      );
      await pumpHermesFrames(tester);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('hermes-live-stop')),
            )
            .onPressed,
        isNull,
      );

      messenger.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'old-status-stop',
        ),
      );
      await pumpHermesFrames(tester);

      expect(find.textContaining('Stop requested.'), findsNothing);
      expect(find.text('Hermes is typing…'), findsOneWidget);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('hermes-live-stop')),
            )
            .onPressed,
        isNotNull,
      );
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'pending Stop keeps its guard through capability replacement settlement',
    (tester) async {
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      final messengerA = _HeldInteractiveMessenger();
      final messengerB = _HeldInteractiveMessenger();
      const identity = LocalDataIdentity.guest();
      final coordinator = HermesTransientStatusLeaseCoordinator();
      final actionsA = HermesInteractiveMessengerActions(
        identity: identity,
        repository: fixture.repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messengerA,
        ownsAuthority: () => true,
      );
      final actionsB = HermesInteractiveMessengerActions(
        identity: identity,
        repository: fixture.repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messengerB,
        ownsAuthority: () => true,
      );
      final scopeA = hermesChatScope(
        fixture.repository,
        fixture.repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsA,
      );
      final scopeB = hermesChatScope(
        fixture.repository,
        fixture.repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsB,
      );
      addTearDown(() {
        if (!messengerA.stop.isCompleted) {
          messengerA.stop.complete(
            const HermesLiveStopResult(
              state: HermesLiveStopState.unavailable,
              clientActionId: null,
            ),
          );
        }
        if (!messengerB.stop.isCompleted) {
          messengerB.stop.complete(
            const HermesLiveStopResult(
              state: HermesLiveStopState.unavailable,
              clientActionId: null,
            ),
          );
        }
      });
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(
          fixture,
          fixture.repository,
          fixture.repository,
          chatScope: scopeA,
        ),
      );
      await tester.pumpAndSettle();
      fixture.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.working,
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      await pumpHermesFrames(tester);
      await tester.tap(find.byKey(const ValueKey('hermes-live-stop')));
      await tester.pump();
      expect(messengerA.stopCalls, 1);

      final container = await _container(tester);
      container.updateOverrides(
        hermesRichOverrides(
          fixture,
          fixture.repository,
          fixture.repository,
          chatScope: scopeB,
        ),
      );
      await pumpHermesFrames(tester);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('hermes-live-stop')),
            )
            .onPressed,
        isNull,
      );

      messengerA.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'old-capability-stop',
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.textContaining('Stop requested.'), findsNothing);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('hermes-live-stop')),
            )
            .onPressed,
        isNotNull,
      );

      await tester.tap(find.byKey(const ValueKey('hermes-live-stop')));
      await tester.pump();
      expect(messengerB.stopCalls, 1);
      messengerB.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.unknown,
          clientActionId: 'current-capability-stop',
        ),
      );
      await pumpHermesFrames(tester);
      expect(
        find.textContaining('Stop request not confirmed.'),
        findsOneWidget,
      );
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'retained Stop callback cannot resolve a successor capability route',
    (tester) async {
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      final messengerA = _HeldInteractiveMessenger();
      final messengerB = _HeldInteractiveMessenger();
      addTearDown(() {
        for (final messenger in [messengerA, messengerB]) {
          if (!messenger.stop.isCompleted) {
            messenger.stop.complete(
              const HermesLiveStopResult(
                state: HermesLiveStopState.unavailable,
                clientActionId: null,
              ),
            );
          }
        }
      });
      const identity = LocalDataIdentity.guest();
      final coordinator = HermesTransientStatusLeaseCoordinator();
      final actionsA = HermesInteractiveMessengerActions(
        identity: identity,
        repository: fixture.repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messengerA,
        ownsAuthority: () => true,
      );
      final actionsB = HermesInteractiveMessengerActions(
        identity: identity,
        repository: fixture.repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messengerB,
        ownsAuthority: () => true,
      );
      final scopeA = hermesChatScope(
        fixture.repository,
        fixture.repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsA,
      );
      final scopeB = hermesChatScope(
        fixture.repository,
        fixture.repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsB,
      );
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(
          fixture,
          fixture.repository,
          fixture.repository,
          chatScope: scopeA,
        ),
      );
      await tester.pumpAndSettle();
      final status = HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      );
      fixture.transientStore.accept(status);
      await pumpHermesFrames(tester);
      final retainedStopA = tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed!;

      final container = await _container(tester);
      container.updateOverrides(
        hermesRichOverrides(
          fixture,
          fixture.repository,
          fixture.repository,
          chatScope: scopeB,
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.text('Hermes is working…'), findsOneWidget);

      retainedStopA();
      await tester.pump();
      expect(messengerA.stopCalls, 0);
      expect(messengerB.stopCalls, 0);

      final freshStopB = tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed!;
      freshStopB();
      await tester.pump();
      expect(messengerA.stopCalls, 0);
      expect(messengerB.stopCalls, 1);
      messengerB.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'fresh-capability-stop',
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.textContaining('Stop requested.'), findsOneWidget);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'capability-only scope replacement preserves chat interaction state',
    (tester) async {
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      final repository = ControlledHermesRepository(fixture.repository);
      addTearDown(repository.dispose);
      final messenger = _HeldInteractiveMessenger();
      const identity = LocalDataIdentity.guest();
      final coordinator = HermesTransientStatusLeaseCoordinator();
      final actionsA = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: null,
        ownsAuthority: () => false,
      );
      final actionsB = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messenger,
        ownsAuthority: () => true,
      );
      final scopeA = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsA,
      );
      final scopeB = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsB,
      );
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(fixture, repository, repository, chatScope: scopeA),
      );
      await tester.pumpAndSettle();
      repository.emitRich(fixture.richMessages);
      repository.emitDelivery(availableDelivery());
      await pumpHermesFrames(tester);
      await showNewestHermesMessage(tester);
      await tester.tap(
        find.byKey(ValueKey('hermes-reply-${fixture.newestMessageId}')),
      );
      await tester.enterText(_field(), 'capability transition draft');
      fixture.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.working,
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      await pumpHermesFrames(tester);
      final historyController = tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .controller;

      final container = await _container(tester);
      container.updateOverrides(
        hermesRichOverrides(fixture, repository, repository, chatScope: scopeB),
      );
      await pumpHermesFrames(tester);

      repository.emitRich([
        ...fixture.richMessages.take(fixture.richMessages.length - 1),
        richMessageWithContent(
          fixture.richMessages.last,
          'POST CAPABILITY TRANSCRIPT UPDATE',
        ),
      ]);
      repository.emitDelivery(
        availableDelivery(
          messages: <int, HermesMessageDelivery>{
            fixture.failedMessageId: HermesMessageDelivery(
              localMessageId: fixture.failedMessageId,
              status: HermesMessageDeliveryStatus.notSent,
              canRetry: true,
              canCancel: false,
            ),
          },
        ),
      );
      fixture.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.typing,
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      await pumpHermesFrames(tester);
      await showNewestHermesMessage(tester);

      expect(
        tester.widget<TextField>(_field()).controller!.text,
        'capability transition draft',
      );
      expect(find.byKey(const ValueKey('hermes-reply-banner')), findsOneWidget);
      expect(find.text('Hermes is typing…'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(HermesMessageHistory),
          matching: find.text('POST CAPABILITY TRANSCRIPT UPDATE'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .deliveryByMessageId[fixture.failedMessageId]
            ?.canRetry,
        isTrue,
      );
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .controller,
        same(historyController),
      );
      final stop = tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed!;
      stop();
      await tester.pump();
      expect(messenger.stopCalls, 1);
      messenger.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'capability-stop',
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.textContaining('Stop requested.'), findsOneWidget);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'capability replacement settles pending queueText without a resend window',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      addTearDown(fixture.dispose);
      final repository = HeldHermesSendRepository(fixture.repository);
      const identity = LocalDataIdentity.guest();
      final coordinator = HermesTransientStatusLeaseCoordinator();
      final actionsA = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: null,
        ownsAuthority: () => false,
      );
      final actionsB = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: _HeldInteractiveMessenger(),
        ownsAuthority: () => true,
      );
      final scopeA = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsA,
      );
      final scopeB = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsB,
      );
      addTearDown(() {
        for (final send in repository.sends) {
          if (!send.release.isCompleted) send.release.complete();
        }
      });
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(fixture, repository, repository, chatScope: scopeA),
      );
      await tester.pumpAndSettle();

      await tester.enterText(_field(), 'Capability-held text');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.sends, hasLength(1));

      final container = await _container(tester);
      container.updateOverrides(
        hermesRichOverrides(fixture, repository, repository, chatScope: scopeB),
      );
      await pumpHermesFrames(tester);
      repository.sends.single.release.complete();
      await tester.pumpAndSettle();
      await showNewestHermesMessage(tester);

      expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
      expect(repository.sends.single.targetLocalMessageId, isNull);
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .richMessages!
            .where((entry) => entry.message.content == 'Capability-held text'),
        hasLength(1),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pump();
      expect(repository.sends, hasLength(1));
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'capability replacement settles pending queueReply without a resend window',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      addTearDown(fixture.dispose);
      final repository = HeldHermesSendRepository(fixture.repository);
      const identity = LocalDataIdentity.guest();
      final coordinator = HermesTransientStatusLeaseCoordinator();
      final actionsA = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: null,
        ownsAuthority: () => false,
      );
      final actionsB = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: _HeldInteractiveMessenger(),
        ownsAuthority: () => true,
      );
      final scopeA = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsA,
      );
      final scopeB = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsB,
      );
      addTearDown(() {
        for (final send in repository.sends) {
          if (!send.release.isCompleted) send.release.complete();
        }
      });
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(fixture, repository, repository, chatScope: scopeA),
      );
      await tester.pumpAndSettle();
      await showNewestHermesMessage(tester);

      await tester.tap(
        find.byKey(ValueKey('hermes-reply-${fixture.newestMessageId}')),
      );
      await tester.enterText(_field(), 'Capability-held reply');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.sends, hasLength(1));

      final container = await _container(tester);
      container.updateOverrides(
        hermesRichOverrides(fixture, repository, repository, chatScope: scopeB),
      );
      await pumpHermesFrames(tester);
      repository.sends.single.release.complete();
      await tester.pumpAndSettle();
      await showNewestHermesMessage(tester);

      final input = tester.widget<HermesChatInput>(
        find.byType(HermesChatInput),
      );
      expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
      expect(input.replyTargetLocalMessageId, isNull);
      expect(
        repository.sends.single.targetLocalMessageId,
        fixture.newestMessageId,
      );
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .richMessages!
            .where((entry) => entry.message.content == 'Capability-held reply'),
        hasLength(1),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pump();
      expect(repository.sends, hasLength(1));
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'capability replacement preserves in-flight local prompt acceptance',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      addTearDown(fixture.dispose);
      final repository = ControlledHermesRepository(fixture.repository);
      addTearDown(repository.dispose);
      final messenger = _HeldInteractiveMessenger();
      const identity = LocalDataIdentity.guest();
      final coordinator = HermesTransientStatusLeaseCoordinator();
      final actionsA = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messenger,
        ownsAuthority: () => true,
      );
      final actionsB = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: null,
        ownsAuthority: () => false,
      );
      final scopeA = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsA,
      );
      final scopeB = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        statusLeaseCoordinator: coordinator,
        interactiveMessengerActions: actionsB,
      );
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(fixture, repository, repository, chatScope: scopeA),
      );
      await tester.pumpAndSettle();
      final prompted = _withOtherPrompt(fixture.richMessages.last);
      repository.emitRich([
        ...fixture.richMessages.take(fixture.richMessages.length - 1),
        prompted,
      ]);
      repository.emitDelivery(availableDelivery());
      await pumpHermesFrames(tester);
      await showNewestHermesMessage(tester);

      await _submitOwnAnswer(tester, 'Capability-held answer');
      await settleHermesSend(tester);
      await tester.pump();
      expect(messenger.answerCalls, 1);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();

      final container = await _container(tester);
      container.updateOverrides(
        hermesRichOverrides(fixture, repository, repository, chatScope: scopeB),
      );
      repository.emitRich([
        ...fixture.richMessages.take(fixture.richMessages.length - 1),
        prompted,
      ]);
      await pumpHermesFrames(tester);
      expect(tester.widget<IconButton>(_sendOwnAnswer()).onPressed, isNull);

      messenger.answer.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
          answerId: 'local-answer',
        ),
      );
      await pumpHermesFrames(tester);

      expect(find.text('Not sent. Your text is still here.'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(
              find.byKey(const ValueKey('hermes-prompt-own-answer')),
            )
            .controller!
            .text,
        'Capability-held answer',
      );
      expect(
        find.byKey(const ValueKey('hermes-prompt-send-as-new-message')),
        findsNothing,
      );
      expect(tester.widget<TextField>(_field()).focusNode!.hasFocus, isTrue);
      expect(
        tester.widget<TextField>(_field()).controller!.text,
        'Capability-held answer',
      );
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'actual account replacement fences late prompt Other with same local id',
    (tester) async {
      final identityB = LocalDataIdentity.authenticated('prompt-account-b');
      final first = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      addTearDown(first.dispose);
      final second = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
        identity: identityB,
      );
      expect(second.db.localDataIdentity, identityB);
      addTearDown(second.dispose);
      final repositoryA = ControlledHermesRepository(first.repository);
      addTearDown(repositoryA.dispose);
      final repositoryB = ControlledHermesRepository(second.repository);
      addTearDown(repositoryB.dispose);
      final messengerA = _HeldInteractiveMessenger();
      final messengerB = _HeldInteractiveMessenger();
      const identityA = LocalDataIdentity.guest();

      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesIdentityDrivenRichApp(
          first: first,
          second: second,
          repositoryA: repositoryA,
          repositoryB: repositoryB,
          identityA: identityA,
          identityB: identityB,
          interactiveA: messengerA,
          interactiveB: messengerB,
        ),
      );
      await tester.pumpAndSettle();
      repositoryA.emitRich([
        ...first.richMessages.take(first.richMessages.length - 1),
        _withOtherPrompt(first.richMessages.last),
      ]);
      repositoryA.emitDelivery(availableDelivery());
      first.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.working,
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      await pumpHermesFrames(tester);
      await showNewestHermesMessage(tester);
      final retainedStopA = tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed!;
      await tester.enterText(_field(), 'A draft must not enter B');
      await _submitOwnAnswer(tester, 'A own answer must not enter B');
      await settleHermesSend(tester);
      await tester.pump();
      expect(messengerA.answerCalls, 1);

      final container = await _container(tester);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identityB);
      await pumpHermesFrames(tester);
      repositoryB.emitRich([
        ...second.richMessages.take(second.richMessages.length - 1),
        _withOtherPrompt(second.richMessages.last),
      ]);
      repositoryB.emitDelivery(availableDelivery());
      second.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.working,
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      await pumpHermesFrames(tester);
      await showNewestHermesMessage(tester);
      expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(tester.widget<TextField>(_field()).focusNode!.hasFocus, isFalse);
      retainedStopA();
      await tester.pump();
      expect(messengerA.stopCalls, 0);
      expect(messengerB.stopCalls, 0);
      final stopB = tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed!;
      stopB();
      await tester.pump();
      expect(messengerA.stopCalls, 0);
      expect(messengerB.stopCalls, 1);
      messengerB.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'account-b-stop',
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.textContaining('Stop requested.'), findsOneWidget);

      messengerA.answer.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
      );
      await pumpHermesFrames(tester);
      expect(
        find.text(
          "Sent. Hermes can't confirm it arrived in time. If nothing happens, reply in the chat.",
        ),
        findsNothing,
      );
      expect(tester.widget<TextField>(_field()).focusNode!.hasFocus, isFalse);
      expect(tester.widget<TextField>(_ownAnswer()).enabled, isTrue);

      await _submitOwnAnswer(tester, 'B own answer');
      await settleHermesSend(tester);
      await tester.pump();
      expect(messengerB.answerCalls, 1);
      messengerB.answer.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
      );
      await pumpHermesFrames(tester);
      expect(
        find.text(
          "Sent. Hermes can't confirm it arrived in time. If nothing happens, reply in the chat.",
        ),
        findsOneWidget,
      );
      expect(tester.widget<TextField>(_field()).focusNode!.hasFocus, isFalse);
      final sentB = await second.repository
          .watchRichConversationMessages(second.conversation.id)
          .first;
      expect(
        sentB.where((entry) => entry.message.content == 'B own answer'),
        hasLength(1),
      );
      expect(
        sentB.where(
          (entry) => entry.message.content == 'A own answer must not enter B',
        ),
        isEmpty,
      );
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'accepted Other cannot focus a successor pushed before deferred focus',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      addTearDown(fixture.dispose);
      final repository = ControlledHermesRepository(fixture.repository);
      addTearDown(repository.dispose);
      final messenger = _HeldInteractiveMessenger();
      const identity = LocalDataIdentity.guest();
      final actions = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messenger,
        ownsAuthority: () => true,
      );
      final scope = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        interactiveMessengerActions: actions,
      );
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(fixture, repository, repository, chatScope: scope),
      );
      await tester.pumpAndSettle();
      repository.emitRich([
        ...fixture.richMessages.take(fixture.richMessages.length - 1),
        _withOtherPrompt(fixture.richMessages.last),
      ]);
      repository.emitDelivery(availableDelivery());
      await pumpHermesFrames(tester);
      await showNewestHermesMessage(tester);
      await _submitOwnAnswer(tester, 'Deferred own answer');
      await settleHermesSend(tester);
      await tester.pump();
      expect(messenger.answerCalls, 1);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();

      messenger.answer.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      final successorController = TextEditingController(
        text: 'successor focus draft',
      );
      final successorFocus = FocusNode();
      addTearDown(successorController.dispose);
      addTearDown(successorFocus.dispose);
      final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: TextField(
                key: const ValueKey('other-successor-field'),
                controller: successorController,
                focusNode: successorFocus,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(successorController.text, 'successor focus draft');
      expect(successorFocus.hasFocus, isFalse);
      final oldComposer = tester.widget<TextField>(
        find.byKey(const ValueKey('hermes-text-field'), skipOffstage: false),
      );
      expect(oldComposer.focusNode!.hasFocus, isFalse);
      expect(oldComposer.controller!.text, isEmpty);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'covered mobile route fences retained controls and pop restores them',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      addTearDown(fixture.dispose);
      final repository = ControlledHermesRepository(fixture.repository);
      addTearDown(repository.dispose);
      final messenger = _HeldInteractiveMessenger();
      const identity = LocalDataIdentity.guest();
      final actions = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: messenger,
        ownsAuthority: () => true,
      );
      final scope = hermesChatScope(
        repository,
        repository,
        fixture.transientStore,
        interactiveMessengerActions: actions,
      );
      addTearDown(() => disposeHermesScreen(tester));
      await tester.pumpWidget(
        hermesRichApp(fixture, repository, repository, chatScope: scope),
      );
      await tester.pumpAndSettle();
      final newest = fixture.richMessages.last;
      repository.emitRich([
        ...fixture.richMessages.take(fixture.richMessages.length - 1),
        _withOtherPrompt(newest),
      ]);
      repository.emitDelivery(availableDelivery());
      fixture.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.working,
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      await pumpHermesFrames(tester);
      await showNewestHermesMessage(tester);
      await tester.enterText(_field(), 'draft stays exact');

      final promptCard = tester.widget<HermesPromptCard>(
        find.byType(HermesPromptCard),
      );
      final retainedAnswer = promptCard.onAnswer!;
      final retainedCommand = tester
          .widget<HermesCommandHelpButton>(find.byType(HermesCommandHelpButton))
          .onInsert;
      final retainedStop = tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed!;
      await _submitOwnAnswer(tester, 'Covered own answer');
      await settleHermesSend(tester);
      await tester.pump();
      expect(messenger.answerCalls, 1);

      final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('successor route')),
          ),
        ),
      );
      final notAttempted = await retainedAnswer(41, 'c0');
      expect(notAttempted.state, HermesPromptAnswerActionState.notAttempted);
      expect(notAttempted.answerId, isNull);
      expect(messenger.answerCalls, 1);
      expect(
        retainedCommand(_command('queue')),
        HermesCommandInsertionResult.stale,
      );
      retainedStop();
      await tester.pump();
      expect(messenger.stopCalls, 0);
      await tester.pumpAndSettle();
      expect(find.text('successor route'), findsOneWidget);
      messenger.answer.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
      );
      await tester.pump();
      final coveredField = tester.widget<TextField>(
        find.byKey(const ValueKey('hermes-text-field'), skipOffstage: false),
      );
      expect(coveredField.controller!.text, 'draft stays exact');
      expect(coveredField.focusNode!.hasFocus, isFalse);

      navigator.pop();
      await tester.pumpAndSettle();
      expect(
        retainedCommand(_command('queue')),
        HermesCommandInsertionResult.inserted,
      );
      await tester.pump();
      expect(
        tester.widget<TextField>(_field()).controller!.text,
        '/queue draft stays exact',
      );
      await tester.tap(
        find.byKey(const ValueKey('hermes-command-help-button')),
      );
      await tester.pumpAndSettle();
      final successorController = TextEditingController(
        text: 'successor draft',
      );
      final successorFocus = FocusNode();
      addTearDown(successorController.dispose);
      addTearDown(successorFocus.dispose);
      await tester.ensureVisible(
        find.byKey(const ValueKey('hermes-insert-steer')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-insert-steer')));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: TextField(
                key: const ValueKey('successor-field'),
                controller: successorController,
                focusNode: successorFocus,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final successorField = tester.widget<TextField>(
        find.byKey(const ValueKey('successor-field')),
      );
      expect(successorField.controller!.text, 'successor draft');
      expect(successorFocus.hasFocus, isFalse);
      final hiddenComposer = tester.widget<TextField>(
        find.byKey(const ValueKey('hermes-text-field'), skipOffstage: false),
      );
      expect(hiddenComposer.focusNode!.hasFocus, isFalse);
      expect(
        hiddenComposer.controller!.text,
        '/steer /queue draft stays exact',
      );

      navigator.pop();
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(_field()).controller!.text,
        '/steer /queue draft stays exact',
      );
      retainedStop();
      await tester.pump();
      expect(messenger.stopCalls, 1);
      messenger.stop.complete(
        const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'covered-route-stop',
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.textContaining('Stop requested.'), findsOneWidget);

      final currentCommand = tester
          .widget<HermesCommandHelpButton>(find.byType(HermesCommandHelpButton))
          .onInsert;
      unawaited(
        navigator.pushReplacement<void, void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('replacement route')),
          ),
        ),
      );
      expect(
        currentCommand(_command('steer')),
        HermesCommandInsertionResult.stale,
      );
      expect(
        (await retainedAnswer(41, 'c0')).state,
        HermesPromptAnswerActionState.notAttempted,
      );
      await tester.pumpAndSettle();
      expect(find.text('replacement route'), findsOneWidget);
      retainedStop();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(messenger.stopCalls, 1);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets('opening search reloads the whole transcript', (tester) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = HeldHermesSendRepository(fixture.repository);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();

    expect(repository.richWindowLimits, [hermesTranscriptWindowSize]);

    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await tester.pumpAndSettle();

    // Match indices address the same list the transcript renders, so search
    // may only run against the whole transcript.
    expect(repository.richWindowLimits, [hermesTranscriptWindowSize, null]);
    final full = await fixture.repository
        .watchRichConversationMessages(fixture.conversation.id)
        .first;
    final searchable = full
        .where(
          (entry) =>
              !entry.message.isDeleted &&
              (entry.message.role == MessageRole.user ||
                  entry.message.role == MessageRole.assistant),
        )
        .length;
    expect(
      tester
          .widget<ConversationSearchBar>(find.byType(ConversationSearchBar))
          .messageContents,
      hasLength(searchable),
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('a deep-linked jump target loads the whole transcript', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = HeldHermesSendRepository(fixture.repository);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: hermesRichOverrides(fixture, repository, repository),
        child: AppCanvas(
          child: ChatScreen(
            conversationId: fixture.conversation.id,
            searchNavigationTarget: SearchNavigationTarget(
              conversationId: fixture.conversation.id,
              messageId: fixture.firstMessageId,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(repository.richWindowLimits, [null]);
    expect(
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget
          ?.messageId,
      fixture.firstMessageId,
    );
    expect(
      find.byKey(ValueKey('hermes-message-${fixture.firstMessageId}')),
      findsOneWidget,
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('a review target outside the window forces a full load', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(fixture.repository);
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();

    // A window that does not contain the blocked message at all.
    repository.emitRich(
      fixture.richMessages
          .where((entry) => entry.message.id != fixture.firstMessageId)
          .toList(growable: false),
    );
    repository.emitDelivery(
      HermesConversationDelivery(
        availability: HermesConversationAvailability.available,
        messages: const {},
        blockedReviewMessageId: fixture.firstMessageId,
      ),
    );
    await pumpHermesFrames(tester);
    expect(repository.richWindowLimits, [hermesTranscriptWindowSize]);

    await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
    await tester.pumpAndSettle();

    // Today an out-of-window jump silently returned; it must load instead.
    expect(repository.richWindowLimits, [hermesTranscriptWindowSize, null]);
    expect(
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget
          ?.messageId,
      fixture.firstMessageId,
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('search waits for the unbounded transcript before rendering', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(fixture.repository);
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();

    // Only a window has arrived so far.
    repository.emitRich(
      fixture.richMessages.sublist(fixture.richMessages.length - 5),
    );
    repository.emitDelivery(availableDelivery());
    await pumpHermesFrames(tester);
    expect(repository.richWindowLimits, [hermesTranscriptWindowSize]);

    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await tester.pumpAndSettle();

    // Re-subscribed unbounded, but nothing has come back yet: match ordinals
    // address the rendered list, so the bar must not open against the window
    // and then renumber when the full transcript lands.
    expect(repository.richWindowLimits, [hermesTranscriptWindowSize, null]);
    expect(find.byType(ConversationSearchBar), findsNothing);

    repository.emitRich(fixture.richMessages);
    await pumpHermesFrames(tester);

    expect(find.byType(ConversationSearchBar), findsOneWidget);
    final searchable = fixture.richMessages
        .where(
          (entry) =>
              !entry.message.isDeleted &&
              (entry.message.role == MessageRole.user ||
                  entry.message.role == MessageRole.assistant),
        )
        .length;
    expect(
      tester
          .widget<ConversationSearchBar>(find.byType(ConversationSearchBar))
          .messageContents,
      hasLength(searchable),
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('the reply banner keeps quoting a target that left the window', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(fixture.repository);
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();
    repository.emitRich(fixture.richMessages);
    repository.emitDelivery(availableDelivery());
    await pumpHermesFrames(tester);

    final target = fixture.richMessages.singleWhere(
      (entry) => entry.message.id == fixture.firstMessageId,
    );
    tester
        .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
        .onReply!(target);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<HermesChatInput>(find.byType(HermesChatInput))
          .replyTarget
          ?.message
          .id,
      fixture.firstMessageId,
    );

    // The newest-anchored window slides forward and drops the target.
    repository.emitRich(
      fixture.richMessages
          .where((entry) => entry.message.id != fixture.firstMessageId)
          .toList(growable: false),
    );
    await pumpHermesFrames(tester);

    expect(
      tester
          .widget<HermesChatInput>(find.byType(HermesChatInput))
          .replyTarget
          ?.message
          .id,
      fixture.firstMessageId,
    );
    expect(find.text('Original message unavailable'), findsNothing);
    expect(find.byKey(const ValueKey('hermes-reply-banner')), findsOneWidget);
    await disposeHermesScreen(tester);
  });
}
